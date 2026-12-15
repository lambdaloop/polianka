defmodule PoliankaWeb.Read.Timeline do
  @moduledoc """
  Which ask cards and decided-ask lines a session page shows (port of the TS hub rule in
  web/views.py `needs_for`: "the topic manager's page collects every session's open items (asks
  bubble up to the topic)", and web/timeline.py `card_events`' ask keep rules + `seen_asks` dedupe).

  * root (topic manager) page: every open ask of the topic, from any session (access, Start,
    action approval, questions), oldest first; plus the recently decided ones (answered, allowed,
    denied, started, cancelled, expired) as one muted line each, newest first
  * other pages: only the asks addressed by that session; decided lines are not shown (unchanged)

  `select/3` is pure; `load/4` reads through `PoliankaWeb.Components.Data`.
  """
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias Polianka.Projection.Inbox
  alias PoliankaWeb.Components.Data

  @decided_max 20

  @doc "Topic asks (any state, any order) → `%{open: [ask], decided: [ask]}` for page `nid`."
  @spec select([map], String.t(), boolean) :: %{open: [map], decided: [map]}
  def select(asks, nid, root?) do
    # an ask the manager answers is never a card or a decided line on a page Lili reads
    asks = asks |> List.wrap() |> Inbox.for_lili() |> dedupe()
    # non-root lists come from open_asks(nid), already scoped to the page (rows may lack node)
    mine? = fn a -> g(a, :node) in [nil, ""] or to_string(g(a, :node)) == nid or to_string(g(a, :session)) == nid end
    scoped = if root?, do: asks, else: Enum.filter(asks, mine?)
    {open, decided} = Enum.split_with(scoped, &(status(&1) == "open"))

    %{
      open: Enum.sort_by(open, &created/1),
      decided: if(root?, do: decided |> Enum.sort_by(&decided_at/1, :desc) |> Enum.take(@decided_max), else: [])
    }
  end

  @doc """
  Load for a page. Root pages read the whole topic's asks; other pages keep `open_asks(nid)`.
  Returns `{:ok, %{open, decided}}` or `:error` (keep what the page has).
  """
  def load(nid, tid, root?, read \\ &Data.read/2) do
    res = if root? and is_binary(tid), do: read.(:asks, [tid]), else: read.(:open_asks, [nid])

    case res do
      {:ok, l} when is_list(l) -> {:ok, select(l, nid, root?)}
      _ -> :error
    end
  end

  @doc "Events that should refresh the root page's cards (any session of the topic)."
  def card_event?(e) do
    t = to_string(g(e, :type) || g(e, :kind))

    String.starts_with?(t, "ask.") or
      String.starts_with?(t, "result.") or t == "post.created" or
      t in ~w(session.access_proposed session.access_changed session.settings_changed session.proposed session.proposal_resolved
              session.proposal_revised grant.changed approval.delegated)
  end

  @doc "Card kind of an ask: :start | :access | :action | :question."
  def kind(a) do
    cls = to_string(g(a, :irreversible_class))
    acc = g(a, :access)
    op = if is_map(acc), do: to_string(g(acc, :op)), else: ""

    cond do
      cls == "access" and (op == "start" or to_string(g(a, :kind)) == "start" or has_opt?(a, "start")) -> :start
      cls == "access" -> :access
      cls == "action" -> :action
      to_string(g(a, :kind)) == "start" -> :start
      true -> :question
    end
  end

  @doc "One muted line for a decided ask: `\"<kicker> <takeaway> → <outcome>\"`."
  def outcome(a) do
    st = status(a)
    ans = g(a, :answer)

    verdict =
      cond do
        st in ["cancelled", "expired", "superseded"] -> st
        ans not in [nil, ""] -> answer_label(a, ans)
        true -> st
      end

    {kicker(kind(a), false), to_string(g(a, :takeaway) || ""), to_string(verdict)}
  end

  def kicker(:start, true), do: "▶ Start session"
  def kicker(:start, false), do: "✓ Start"
  def kicker(:access, true), do: "🔑 Access request"
  def kicker(:access, false), do: "✓ Access"
  def kicker(:action, true), do: "⚠ Approve action"
  def kicker(:action, false), do: "✓ Action"
  def kicker(_, true), do: "❓ Question"
  def kicker(_, false), do: "✓ Question"

  def status(a), do: to_string(g(a, :status) || "open")

  # answers can be stored raw or as JSON: "id", {"choice"|"option"|"id": id, "text": note},
  # {"options": [ids]}, or a question set {"answers": {qid: {option(s), text}}}. Never show a raw map.
  defp answer_label(a, ans) do
    case decode_answer(ans) do
      %{} = m -> map_answer(a, m)
      l when is_list(l) -> l |> Enum.map(&label_of(opts(a), to_string(&1))) |> Enum.join(", ")
      nil -> ""
      v -> label_of(opts(a), to_string(v))
    end
  end

  defp decode_answer(b) when is_binary(b) do
    case JSON.decode(b) do
      {:ok, v} when is_map(v) or is_list(v) or is_binary(v) -> v
      _ -> b
    end
  end

  defp decode_answer(v), do: v

  defp map_answer(a, m) do
    cond do
      is_map(g(m, :answers)) -> set_lines(a, g(m, :answers)) |> Enum.map(fn {_q, txt} -> txt end) |> Enum.join("; ")
      true -> option_text(opts(a), m)
    end
  end

  # one answer object → "Label, Label — note"
  defp option_text(os, m) do
    ids =
      case g(m, :options) do
        l when is_list(l) -> Enum.map(l, &to_string/1)
        _ -> Enum.reject([g(m, :option) || g(m, :choice) || g(m, :id)], &(&1 in [nil, ""])) |> Enum.map(&to_string/1)
      end

    labels = ids |> Enum.map(&label_of(os, &1)) |> Enum.join(", ")
    txt = g(m, :text)
    txt = if is_binary(txt) and txt != "", do: txt, else: nil

    cond do
      labels != "" and txt -> labels <> " — " <> txt
      labels != "" -> labels
      txt -> txt
      true -> "answered"
    end
  end

  @doc "A question set's answers as [{question, text}] (option labels, then the note after ' — '); [] otherwise."
  def answer_lines(a) do
    case decode_answer(g(a, :answer)) do
      %{} = m -> if is_map(g(m, :answers)), do: set_lines(a, g(m, :answers)), else: []
      _ -> []
    end
  end

  # the answer under `qid`, whether the map is keyed by strings or atoms (never creates an atom)
  defp answer_for(answers, qid) do
    case Map.fetch(answers, qid) do
      {:ok, v} when v not in [nil, false] -> v
      _ -> Enum.find_value(answers, %{}, fn {k, v} -> if to_string(k) == qid and v, do: v end)
    end
  end

  defp set_lines(a, answers) do
    qs =
      case decode_answer(g(a, :questions)) do
        l when is_list(l) -> l
        _ -> []
      end

    qs = if qs == [], do: Enum.map(answers, fn {k, _} -> %{"id" => to_string(k)} end), else: qs

    Enum.map(qs, fn q ->
      qid = to_string(g(q, :id))
      s = answer_for(answers, qid)

      os =
        case g(q, :options) do
          l when is_list(l) -> l
          _ -> []
        end

      txt = if is_map(s), do: option_text(os, s), else: label_of(os, to_string(s))
      {to_string(g(q, :question) || qid), txt}
    end)
  end

  defp label_of(os, id) do
    case Enum.find(os, &(opt_id(&1) == id)) do
      nil -> id
      o -> opt_label(o)
    end
  end

  @doc "Short time of the decision (HH:MM, UTC) or nil."
  def decided_time(a) do
    at =
      case decode_answer(g(a, :answer)) do
        %{} = m -> g(m, :at)
        _ -> nil
      end || g(a, :closed_at) || g(a, :answered_at)

    case at && DateTime.from_iso8601(to_string(at)) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%MZ")
      _ -> nil
    end
  end

  defp has_opt?(a, id), do: Enum.any?(opts(a), &(opt_id(&1) == id))

  defp opts(a) do
    case g(a, :options) do
      l when is_list(l) ->
        l

      b when is_binary(b) ->
        case JSON.decode(b) do
          {:ok, l} when is_list(l) -> l
          _ -> []
        end

      _ ->
        []
    end
  end

  defp opt_id(o) when is_binary(o), do: o
  defp opt_id(o) when is_map(o), do: to_string(g(o, :id) || g(o, :label) || g(o, :text) || g(o, :value))
  defp opt_id(o), do: to_string(o)
  defp opt_label(o) when is_map(o), do: to_string(g(o, :label) || g(o, :text) || opt_id(o))
  defp opt_label(o), do: opt_id(o)

  # an ask re-sent (resync) shows once: keep the newest row per id
  defp dedupe(asks) do
    asks
    |> Enum.reduce(%{}, fn a, acc ->
      id = to_string(g(a, :id))

      case acc do
        %{^id => b} -> if decided_at(a) >= decided_at(b), do: Map.put(acc, id, a), else: acc
        _ -> Map.put(acc, id, a)
      end
    end)
    |> Map.values()
  end

  defp created(a), do: to_string(g(a, :created_at) || "")

  defp decided_at(a),
    do: to_string(g(a, :closed_at) || g(a, :answered_at) || g(a, :updated_at) || g(a, :created_at) || "")

  # ---- inline chat cards (TS web/timeline.py card_events + anchor) ----------------------------

  @doc """
  Chat cards for page `nid` as pseudo transcript entries (`kind: "card"`, stable `entry_id`, `ts`),
  oldest first. Root (topic manager): every session's asks (open card, or its decided line), grant
  made/revoked lines, and ✔ completed lines of all sessions. Other pages: grants made for that
  session and ✔ lines of its children (asks keep their own box there).
  """
  def cards(nid, tid, root?, read \\ &Data.read/2) do
    tabs = card_tables(read, tid, nid, root?)
    tab = &Map.get(tabs, &1, [])
    names = Map.new(tab.("sessions"), &{to_string(g(&1, :id)), to_string(g(&1, :name) || g(&1, :title) || g(&1, :id))})
    from = fn id -> id && names[to_string(id)] end
    # a session's own turn reports (the manager chat already has them as polianka.report entries)
    reports = tab.("reports")
    posts = if reports == [] or root?, do: [], else: tab.("posts") ++ tab.("results")
    items = chat_items(tab, nid, root?)

    build_cards(
      nid,
      root?,
      %{
        asks: if(root?, do: Inbox.for_lili(tab.("asks")), else: []),
        grants: tab.("grants"),
        sessions: tab.("sessions"),
        reports: reports,
        posts: posts,
        items: items
      },
      from
    )
  end

  defp table_rows(read, tid, table, opts \\ nil) do
    case is_binary(tid) && table_read(read, tid, table, opts) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp own_reports(read, nid) do
    case read.(:reported, [nid]) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  # the manager chat shows every session's claims, notes and key results at their time; a session's own
  # page shows each of its posts and results as a card at its time
  defp chat_items(tab, nid, true) do
    cached_items(tab, nid, all: true, notes: true, versions: true)
  end

  defp chat_items(tab, nid, _root?) do
    cached_items(tab, nid, only: nid, versions: true)
  end

  @doc false
  def build_cards(nid, root?, %{asks: asks, grants: grants, sessions: sessions} = src, from) do
    archived = for s <- sessions, g(s, :archived_at) not in [nil, ""], into: MapSet.new(), do: to_string(g(s, :id))

    ask_cards =
      for a <- dedupe(asks),
          src = to_string(g(a, :node) || g(a, :session)),
          src != nid or root?,
          not MapSet.member?(archived, src) do
        card(:ask, g(a, :id), g(a, :created_at), a, from.(src))
      end

    grant_cards = Enum.flat_map(grants, &grant_cards(&1, nid, root?, from))
    done_cards = done_cards(sessions, nid, root?, archived, from)

    report_cards =
      for r <- report_rows(nid, src[:reports] || [], src[:posts] || []) do
        card(:report, "#{g(r, :at)}", g(r, :at), r, from.(nid))
      end

    items = src[:items] || []

    (ask_cards ++ grant_cards ++ done_cards ++ report_cards ++ item_cards(items, root?, archived, from))
    |> Enum.concat(change_cards(items, archived, from))
    |> Enum.reject(&(&1.ts in [nil, ""]))
    |> Enum.sort_by(&tkey(&1.ts))
    |> collapse_updates()
  end

  defp done_cards(sessions, nid, root?, archived, from) do
    for s <- sessions,
        sid = to_string(g(s, :id)),
        sid != nid,
        g(s, :completed_at) not in [nil, ""],
        not MapSet.member?(archived, sid),
        root? or to_string(g(s, :parent)) == nid do
      card(:done, sid, g(s, :completed_at), s, from.(sid))
    end
  end

  defp item_cards(items, root?, archived, from) do
    for it <- items, src = to_string(it[:node] || ""), not MapSet.member?(archived, src) do
      cond do
        it[:upd] -> card(:update, it.id, it.at, it, from.(src))
        note?(it) -> card(:note, it.id, it.at, it, from.(src))
        true -> card(:item, it.id, it.at, Map.put(it, :full, not root?), from.(src))
      end
    end
  end

  defp change_cards(items, archived, from) do
    for it <- items,
        src = to_string(it[:node] || ""),
        not MapSet.member?(archived, src),
        row = claim_change(it) do
      card(:note, "#{it.id}-v#{row.v}", row.at, row, from.(src))
    end
  end

  defp grant_cards(gr, nid, root?, from) do
    gs = to_string(g(gr, :node) || "")

    if root? or gs == nid do
      id = g(gr, :policy_id) || g(gr, :grant_id)
      made = card(:grant, "#{id}-c", g(gr, :created_at), Map.put(gr, :op, "created"), from.(gs))

      rev =
        g(gr, :revoked_at) not in [nil, ""] &&
          card(:grant, "#{id}-r", g(gr, :revoked_at), Map.put(gr, :op, "revoked"), from.(gs))

      if rev, do: [made, rev], else: [made]
    else
      []
    end
  end

  @doc """
  A claim whose latest version narrowed or retracted it: a muted note row
  `claim narrowed: <title> (<reason>)` dated at that version (nil otherwise).
  """
  def claim_change(%{kind: "result", cl: %{versions: [_, _ | _] = vs} = cl} = it) do
    last = List.last(vs)

    if last.kind in ~w(narrowed retracted) and last.at not in [nil, ""] do
      why = if is_binary(last.reason) and last.reason not in ["", "migrated"], do: " (#{last.reason})", else: ""
      text = "claim #{last.kind}: #{cl.title}#{why}"

      %{
        id: it.id <> "-change",
        node: it[:node],
        at: last.at,
        v: last.v,
        takeaway: text,
        text: text,
        kind: "post",
        level: "fyi",
        key: false
      }
    end
  end

  def claim_change(_), do: nil

  @doc "A post with no figure, table, video or file (any level, old milestones included): a muted one-line note (claims-only mapping)."
  def note?(it),
    do:
      it[:kind] == "post" and it[:key] != true and
        (it[:level] == "plan" or not PoliankaWeb.ReportLive.Model.evidence?(it))

  # consecutive updates of one kind (a run of hot-reloads) show as one line with the latest text and a count
  defp collapse_updates(cards) do
    cards
    |> Enum.reduce([], fn
      %{_card: :update} = c, [%{_card: :update} = p | rest] ->
        if {c.row.upd.kind, c.row.upd.bad} == {p.row.upd.kind, p.row.upd.bad} do
          [put_in(c.row[:upd], %{c.row.upd | n: p.row.upd.n + c.row.upd.n, bad: c.row.upd.bad}) | rest]
        else
          [c, p | rest]
        end

      c, acc ->
        [c | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  Turn reports worth a card: with a takeaway, and not a repeat of a post or result the session
  already made (same normalised title).
  """
  def report_rows(nid, reports, posts) do
    seen =
      for p <- posts,
          to_string(g(p, :node) || g(p, :session) || nid) == nid,
          k = PoliankaWeb.ReportCard.key(g(p, :takeaway) || g(p, :claim) || ""),
          k != "",
          into: MapSet.new(),
          do: k

    for r <- reports,
        is_map(r),
        tk = to_string(g(r, :takeaway) || ""),
        String.trim(tk) != "",
        not MapSet.member?(seen, PoliankaWeb.ReportCard.key(tk)),
        do: r
  end

  defp card(type, id, ts, row, from),
    do: %{kind: "card", entry_id: "card-#{type}-#{id}", ts: ts && to_string(ts), _card: type, row: row, from: from}

  @doc """
  Interleave `cards` into a transcript page (TS `anchor`): each card goes after the latest entry at or
  before it. Cards older than the page's first entry are kept only when `complete:` (the page starts
  the transcript); cards newer than its last entry only when `newest:` (it is the latest page).
  """
  def merge(entries, cards, opts \\ [])

  # an empty partial page (a refresh with nothing new) places no cards: load_cards handles new ones
  def merge([], cards, [_ | _] = opts) do
    if opts[:complete] == true or opts[:open_last] == true, do: merge_page([], cards, opts), else: []
  end

  def merge(entries, cards, opts), do: merge_page(entries, cards, opts)

  defp merge_page(entries, cards, opts) do
    ets = for e <- entries, t = ets(e), do: tkey(t)
    lo = if opts[:complete] or ets == [], do: nil, else: Enum.min(ets)
    hi = if opts[:newest] != false or ets == [], do: nil, else: Enum.max(ets)

    {old_open, cards} =
      Enum.split_with(cards, fn c -> opts[:open_last] == true and lo != nil and tkey(c.ts) < lo and open_card?(c) end)

    cards =
      Enum.filter(cards, fn c ->
        k = tkey(c.ts)
        (lo == nil or k >= lo) and (hi == nil or k <= hi)
      end)

    merged = if cards == [], do: entries, else: interleave(entries, Enum.sort_by(cards, &tkey(&1.ts)), [])
    merged ++ Enum.sort_by(old_open, &tkey(&1.ts))
  end

  defp open_card?(c), do: c[:_card] == :ask and status(c.row) == "open"

  defp interleave([], cards, acc), do: cards |> Enum.reduce(acc, &place/2) |> Enum.reverse()
  defp interleave(es, [], acc), do: Enum.reverse(acc, es)

  defp interleave([e | es] = all, [c | cs] = cards, acc) do
    case ets(e) do
      nil -> interleave(es, cards, [e | acc])
      t -> if tkey(c.ts) < tkey(t), do: interleave(all, cs, place(c, acc)), else: interleave(es, cards, [e | acc])
    end
  end

  # a turn report whose takeaway just repeats the assistant message before it adds nothing to the chat
  defp place(%{_card: :report, row: r} = c, acc) do
    tk = norm(g(r, :takeaway))
    prev = Enum.find(acc, &(g(&1, :kind) != "card"))

    if tk != "" and prev != nil and String.contains?(norm(texts(prev)), String.slice(tk, 0, 80)),
      do: acc,
      else: [c | acc]
  end

  defp place(c, acc), do: [c | acc]

  defp norm(s), do: s |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/u, " ") |> String.trim()

  defp texts(v) when is_binary(v), do: v
  defp texts(v) when is_map(v), do: v |> Map.values() |> Enum.map_join(" ", &texts/1)
  defp texts(v) when is_list(v), do: Enum.map_join(v, " ", &texts/1)
  defp texts(_), do: ""

  defp ets(e), do: g(g(e, :body) || %{}, :ts) || g(e, :ts)

  @doc "Sortable key of a timestamp (ISO 8601 string, unix seconds or ms)."
  def tkey(nil), do: 0
  def tkey(n) when is_integer(n), do: if(n > 10_000_000_000, do: n / 1000, else: n * 1.0)
  def tkey(n) when is_float(n), do: if(n > 1.0e10, do: n / 1000, else: n)

  def tkey(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        DateTime.to_unix(dt, :microsecond) / 1_000_000

      _ ->
        case NaiveDateTime.from_iso8601(s) do
          {:ok, n} ->
            DateTime.from_naive!(n, "Etc/UTC") |> DateTime.to_unix(:microsecond) |> Kernel./(1_000_000)

          _ ->
            case Float.parse(s) do
              {f, _} -> tkey(f)
              :error -> 0
            end
        end
    end
  end

  def tkey(_), do: 0

  @doc "Muted line for a grant row (`op` created|revoked)."
  def grant_line(gr) do
    what = g(gr, :allows) || g(gr, :scope) || g(gr, :d12_class) || "access"
    what = if is_binary(what), do: what, else: JSON.encode!(what)
    verb = if g(gr, :op) == "revoked", do: "revoked", else: "granted"
    via = g(gr, :via)
    {verb, String.slice(what, 0, 160), via && to_string(via)}
  end

  defp table_read(read, tid, table, nil), do: read.(:table, [tid, table])
  defp table_read(read, tid, table, opts), do: read.(:table, [tid, table, opts])

  # every table a page's cards need, read at once (each read copies a whole table: they ran one after another).
  # A session's own page reads only its own rows of posts, results and grants (`where:`), and the attachments of
  # those posts: the cards it shows are built from nothing else (`chat_items/3`, `grant_cards/4`, `report_rows/3`)
  defp card_tables(read, tid, nid, root?) do
    sess = ~w(id name title archived_at completed_at parent outcome)
    plain = if(root?, do: ~w(grants posts results attachments asks), else: [])
    own = fn -> if root?, do: [], else: own_reports(read, nid) end
    mine = fn t -> table_rows(read, tid, t, where: [{"node", nid}]) end

    [{"sessions", fn -> table_rows(read, tid, "sessions", fields: sess) end}, {"reports", own}]
    |> Kernel.++(if root?, do: [], else: for(t <- ~w(grants posts results), do: {t, fn -> mine.(t) end}))
    |> Kernel.++(for t <- plain, do: {t, fn -> table_rows(read, tid, t) end})
    |> Task.async_stream(fn {k, f} -> {k, f.()} end, timeout: 5_000, on_timeout: :kill_task, ordered: false)
    |> Enum.flat_map(fn
      {:ok, kv} -> [kv]
      _ -> []
    end)
    |> Map.new()
    |> own_attachments(read, tid, root?)
  end

  defp own_attachments(tabs, _read, _tid, true), do: tabs

  defp own_attachments(tabs, read, tid, false) do
    ids = for r <- Map.get(tabs, "posts", []), is_binary(r["id"]), do: r["id"]
    ids = ids ++ for r <- Map.get(tabs, "results", []), is_binary(r["post"]), do: r["post"]

    case Enum.uniq(ids) do
      [] -> tabs
      ids -> Map.put(tabs, "attachments", table_rows(read, tid, "attachments", where: [{"post", ids}]))
    end
  end

  # the chat items only change when a post, result or attachment does: kept per page while those rows are the same
  # (a fold of any other table, or a status change, would otherwise rebuild them, about 200 ms on a big topic)
  defp cached_items(tab, nid, opts) do
    {p, r, a} = {tab.("posts"), tab.("results"), tab.("attachments")}
    hash = :erlang.phash2({p, r, a, opts}, 4_294_967_296)
    alias PoliankaWeb.ReportLive.Model, as: Feed
    PoliankaWeb.PageCache.content({:items, nid}, hash, fn -> Feed.chat_items(p, r, a, opts) end)
  end
end
