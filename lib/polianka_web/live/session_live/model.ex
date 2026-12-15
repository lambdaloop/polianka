defmodule PoliankaWeb.SessionLive.Model do
  @moduledoc """
  Pure helpers of the session page: read shapes, flags, pending-bubble facts, cache stats (no socket writes).
  """
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.Read.Timeline
  alias PoliankaWeb.SessionLive.Cards
  import PoliankaWeb.Components.Data, only: [g: 2]

  # ---- live text (74, H3, H29, robustness 8). Chunks are a LiveView stream, so each flush sends only the
  # appended text. `live`: nil | :on | :done. A finished message stays until a newer transcript entry
  # has landed (no vanish/reappear), at most ~4 s. `live_stalled`: no text for @stall_ms while streaming.
  @stall_ms 20_000
  @cache_keep 400

  # The page holds only the cards of the loaded transcript window (plus open asks); older ones come with
  # "load older" from the full list (`all_cards/1`). A manager chat has megabytes of cards for its topic.
  @doc false
  def window_cards(cards, page) do
    case page do
      {:ok, p} when is_list(cards) ->
        lo = card_lo(g(p, :entries) || [], g(p, :cursor))
        Enum.filter(cards, &Cards.in_window?(&1, lo))

      _ ->
        cards
    end
  end

  def slim_topic({:ok, t}) do
    row = g(t, :topic) || %{}
    {:ok, %{topic: %{name: g(row, :name), title: g(row, :title), online: g(row, :online)}}}
  end

  def slim_topic(e), do: e

  def own_watches({:ok, ws}, nid) when is_list(ws), do: {:ok, Enum.filter(ws, &(to_string(g(&1, :owner)) == nid))}
  def own_watches(e, _), do: e

  def placeholder(:cards), do: []
  def placeholder(:report), do: false
  def placeholder(:task), do: nil
  def placeholder(:jb), do: nil
  def placeholder(_), do: {:error, :timeout}

  # Data.read wraps results as {:ok, v} or passes v through; old snapshots have no :task
  def task_of(d) do
    case Map.get(d, :task) do
      {:ok, %{} = t} -> t
      %{"task" => _} = t -> t
      _ -> nil
    end
  end

  # does this session have a report, a result, a post, an ask or an intent: one row of its own per table is
  # enough (`where:`/`limit:`; a node that does not know them sends the whole table and the predicate decides)
  def report?(tid, nid) do
    ~w(reports results posts asks intents)
    |> Task.async_stream(
      fn tb ->
        key = if tb == "reports", do: :session, else: :node

        [key, :session]
        |> Enum.uniq()
        |> Enum.any?(fn f ->
          probe = [where: [{to_string(f), nid}], limit: 1]

          case Data.read(:table, [tid, tb, probe]) do
            {:ok, l} when is_list(l) -> Enum.any?(l, &(to_string(g(&1, key) || g(&1, :session)) == nid))
            _ -> false
          end
        end)
      end,
      timeout: 5_000,
      on_timeout: :kill_task
    )
    |> Enum.any?(&match?({:ok, true}, &1))
  end

  def topic_id(node) do
    case g(node, :topic) do
      %{} = t -> to_string(g(t, :id))
      nil -> if(t = g(node, :topic_id), do: to_string(t))
      t -> to_string(t)
    end
  end

  def topic_name_of({:ok, t}) do
    with row when is_map(row) <- g(t, :topic),
         name when not is_nil(name) <- g(row, :name) || g(row, :title) do
      to_string(name)
    else
      _ -> nil
    end
  end

  def topic_name_of(_), do: nil

  # Header facts the TS hub shows: topic online, armed jobs owned by this session, report present.
  def head_info(_node, nid, d) do
    online =
      case d.topic do
        {:ok, t} -> g(g(t, :topic) || %{}, :online) not in [0, false]
        _ -> true
      end

    ws =
      case d.watches do
        {:ok, ws} when is_list(ws) -> Enum.filter(ws, &(to_string(g(&1, :owner)) == nid))
        _ -> []
      end

    jb =
      if Map.has_key?(d, :jb) do
        d.jb
      else
        case PoliankaWeb.Read.Jobs.pop(nid) do
          {:ok, j} -> j.badge
          _ -> nil
        end
      end

    jobs = (jb && jb.n) || Enum.count(ws, &(to_string(g(&1, :state)) == "armed"))
    wmap = Map.new(ws, &{to_string(g(&1, :name)), %{id: g(&1, :id), name: g(&1, :name), at: g(&1, :created_at)}})

    %{topic_online: online, jobs: jobs, jb: jb, has_report: d.report == true, wmap: wmap}
  end

  def topic_name(node) do
    case g(node, :topic) do
      %{} = t -> g(t, :title) || g(t, :name) || g(t, :id)
      _ -> g(node, :topic_name) || g(node, :topic)
    end
  end

  def restore_item(%{"idem" => i, "text" => t} = it) do
    mode = if it["mode"] == "follow_up", do: :follow_up, else: :send
    %{idem: i, text: t, mode: mode, state: :sending, sent_at: if(is_integer(it["at"]), do: it["at"])}
  end

  # the composer's queue lists only commands still open at the hub; no Resend there, a second send would deliver twice
  def open_cmds(cmds), do: Enum.filter(cmds || [], &(&1["status"] in ["queued", "sent"]))

  def entry_key(e), do: to_string(g(e, :entry_id) || g(e, :id))

  # hub_watch call -> the job it started (TS hub-side "Job NAME started" line under the call).
  def job_of(e, wmap) when map_size(wmap) > 0 do
    tool = g(g(e, :body) || %{}, :tool) || %{}
    args = g(tool, :args)
    name = is_map(args) && (g(args, :name) || g(args, :id))

    if (to_string(g(tool, :name)) == "hub_watch" and name) && wmap[to_string(name)],
      do: Map.put(e, :_job, wmap[to_string(name)]),
      else: e
  end

  def job_of(e, _), do: e

  defdelegate card_lo(entries, cursor), to: Cards

  # a row new to the page that shows below an earlier bubble (a tool result only closes its call row above)
  def new_row?(e, before),
    do: to_string(g(e, :kind)) not in ["user", "tool_result"] and not MapSet.member?(before, entry_key(e))

  def pend_dom(idem), do: "e-pend-" <> String.replace(to_string(idem), ~r/[^A-Za-z0-9_-]/, "_")

  def pend_row(p),
    do: %{
      entry_id: "pend-" <> to_string(p.idem),
      _dom: pend_dom(p.idem),
      kind: "pend",
      text: p[:text] || "",
      idem: p.idem,
      state: pend_state(p),
      mode: p[:mode],
      atts: p[:atts] || []
    }

  @doc false
  # a sent message landed when a user row has its text: the same text, or (sent from this page, a row
  # written after the send) a row that contains it, because jcode joins messages queued while it was busy
  # (and hub notices) into one user row. Without this the bubble stayed beside the real row (doubled)
  # and turned "unconfirmed" after 30 s (looked like a failed send).
  def pend_landed?(p, text, ms) do
    # rows carry Lili's "[Lili · <date> <time>Z]" header (Session.Server.lili_mark): compare without it, and with
    # line ends normalised (a row can carry CRLF where the bubble has LF)
    text = String.trim(String.replace(normal_lines(text), ~r/\A\[Lili · [^\]]*\]\s*/u, ""))
    pt = String.trim(normal_lines(p[:text] || ""))
    # a row written before this send is an earlier message with the same text ("hello" twice), never this one
    # a bubble restored from the browser has no :at (it was not sent from this page) but keeps the send time
    # as :sent_at: it bounds "written before this send" the same way
    at = if is_integer(p[:at]), do: p[:at], else: p[:sent_at]
    recent = not (is_integer(at) and is_integer(ms)) or ms >= at - Polianka.Config.get(:pend_row_slack_ms)

    cond do
      pt == "" or not recent -> false
      text == pt -> true
      is_integer(p[:at]) and is_integer(ms) -> String.contains?(text, pt)
      # a restored bubble whose message jcode joined with others into one row: only a text long enough not to
      # match any later row by accident
      is_integer(p[:sent_at]) and is_integer(ms) and String.length(pt) >= 8 -> String.contains?(text, pt)
      true -> false
    end
  end

  # the command id a stored row carries (body.cmd_id, set from the send's command). A resend goes out under
  # "<cmd>~<n>": the same message, so the suffix is dropped on both sides. Identity by command id needs neither the
  # row's clock nor its text (a row far from the send's time, or joined with others, still belongs to its bubble).
  def row_cmd(e) do
    c = g(e, :cmd_id) || g(g(e, :body) || %{}, :cmd_id)
    if is_binary(c) and c != "", do: base_cmd(c)
  end

  def base_cmd(c), do: String.replace(c, ~r/~\d+\z/, "")

  # is this stored user row the bubble's own message? (by command id, by the composer's idem key, or by text)
  def row_is_bubble?(p, e) do
    rc = row_cmd(e)
    text = to_string(g(e, :text) || g(g(e, :body) || %{}, :text))

    (is_binary(p[:cid]) and rc != nil and base_cmd(p[:cid]) == rc) or g(e, :idem) == p.idem or
      pend_landed?(p, text, entry_ms(e))
  end

  defp normal_lines(t), do: String.replace(to_string(t), "\r\n", "\n")

  def entry_ms(e) do
    case g(e, :ts) || g(e, :at) do
      t when is_binary(t) ->
        case DateTime.from_iso8601(t) do
          {:ok, d, _} -> DateTime.to_unix(d, :millisecond)
          _ -> nil
        end

      t when is_integer(t) ->
        t

      _ ->
        nil
    end
  end

  def pend_ms, do: Polianka.Config.get(:pend_confirm_ms)

  def pend_state(p), do: Map.get(p, :state, :sending)

  def clean_answer(%{} = v) do
    opt = present(v["option"])
    opts = for o <- List.wrap(v["options"]), present(o), do: o
    text = present(v["text"])

    m =
      %{"option" => opt, "options" => if(opts == [], do: nil, else: opts), "text" => text}
      |> Map.reject(fn {_, x} -> is_nil(x) end)

    if m == %{}, do: nil, else: m
  end

  def clean_answer(_), do: nil

  # a question set's answers[qid][...] from the form: blank questions are left out
  def clean_answers(raw), do: for({qid, v} <- raw, v = clean_answer(v), into: %{}, do: {qid, v})

  def stall_ms, do: Polianka.Config.get(:live_stall_ms) || @stall_ms

  # the clock a live draft ages on; a test pins it with live_clock_ms instead of racing the wall clock
  def live_now_ms, do: Polianka.Config.get(:live_clock_ms) || System.monotonic_time(:millisecond)

  # Own events come in bursts (a turn emits dozens). The first one refreshes at once; the rest of the
  # burst is coalesced into one trailing refresh per ev_ms() (app env :test_session_ev_ms, 0 disables).
  # The asks/cards read (several table copies) only runs when the burst had an event that can change them.
  def ev_ms, do: Polianka.Config.get(:test_session_ev_ms)

  def merge_flags(nil, fl), do: fl
  def merge_flags(a, b), do: %{node: a.node or b.node, tx: a.tx or b.tx, asks: a.asks or b.asks}

  # What a burst of own events can change. Event type table:
  #   presence.* autonomy.* mode.* watch.* job.*   -> nothing on this page's node/transcript/asks
  #                                                   (jobs badge has its own debounced path)
  #   session.* control.* input.* node.* studio.*  -> node row (status, model, access...)
  #   everything except the meta group above       -> transcript tail (entries, tool calls, text)
  #   untyped, ask.* claim.* post.* card.* result.* and Timeline.card_event? -> asks and cards
  @doc false
  def refresh_flags(evs) do
    ts = Enum.map(evs, &etype/1)
    meta = fn t -> t != "" and String.starts_with?(t, ["presence.", "autonomy.", "mode.", "watch.", "job."]) end

    %{
      asks: Enum.any?(evs, &asks_event?/1),
      tx: Enum.any?(ts, &(not meta.(&1))),
      node:
        Enum.any?(
          ts,
          &(&1 == "" or String.starts_with?(&1, ["session.", "control.", "input.", "node.", "studio.", "subagent."]))
        )
    }
  end

  defp etype(e), do: to_string(g(e, :type) || g(e, :kind))

  # untyped events, cards and anything ask/claim/post/result shaped can change the asks and inline cards
  defp asks_event?(e) do
    t = to_string(g(e, :type) || g(e, :kind))
    t == "" or Timeline.card_event?(e) or String.starts_with?(t, ["ask.", "claim.", "post.", "card.", "result."])
  end

  def present(nil), do: nil
  def present(""), do: nil
  def present(s), do: s

  def fmt(r) when is_binary(r), do: r
  def fmt({:bad_arg, m}) when is_binary(m), do: m
  def fmt({:broker, e}), do: "broker: " <> fmt(e)
  def fmt(r) when is_atom(r), do: Atom.to_string(r) |> String.replace("_", " ")
  def fmt(r), do: inspect(r)

  def controls_mod(m), do: if(Code.ensure_loaded?(m), do: m)

  def truthy(v), do: v in [true, 1, "1", "true"]

  # Runs while the dead render is parsed (stylesheets are loaded by then, nothing painted yet): put the
  # transcript's scroller at the bottom before the first frame, so the page opens on the newest
  # message without a visible scroll. Inert after LiveView patches (scripts are not re-run).
  def pin_script(nid) do
    nid = Phoenix.HTML.javascript_escape(to_string(nid))

    Phoenix.HTML.raw(
      ~s|<script>(function(){var e;try{history.scrollRestoration="manual";e=document.getElementById("transcript-#{nid}");| <>
        ~s|for(var n=e&&e.parentElement;n&&n!==document.body;n=n.parentElement){var o=getComputedStyle(n).overflowY;| <>
        ~s|if((o==="auto"\|\|o==="scroll")&&n.scrollHeight>n.clientHeight+1){n.scrollTop=n.scrollHeight;return}}| <>
        ~s|var s=document.scrollingElement\|\|document.documentElement;s.scrollTop=s.scrollHeight}catch(x){}finally{if(e)e.style.visibility=""}})();</script>|
    )
  end

  def model_label(s) do
    m =
      case g(s, :model) do
        m when m in [nil, ""] -> "default model"
        m -> m |> to_string() |> String.split("/") |> List.last()
      end

    t =
      case g(s, :thinking) do
        t when t in [nil, ""] -> "default thinking"
        t -> t
      end

    "#{m} · #{t}"
  end

  @doc """
  Cache usage of the loaded assistant messages, keyed by entry id: `{ord, cache_read, prompt}` where prompt =
  input + cache_read + cache_write (pi usage: input excludes the cached part). Only entries whose usage carries
  `cache_read` count; the newest #{@cache_keep} are kept.
  """
  def cache_track(us, entries) do
    new =
      for e <- entries,
          b = g(e, :body) || %{},
          u = g(b, :usage) || g(e, :usage),
          is_map(u),
          read = g(u, :cache_read),
          is_number(read),
          into: %{} do
        prompt = read + num0(g(u, :input)) + num0(g(u, :cache_write))
        {to_string(g(e, :entry_id) || g(b, :entry_id)), {g(e, :ord) || 0, read, prompt}}
      end

    us = Map.merge(us || %{}, new)

    if map_size(us) > @cache_keep,
      do: us |> Enum.sort_by(fn {_, {o, _, _}} -> -o end) |> Enum.take(@cache_keep) |> Map.new(),
      else: us
  end

  defp num0(n) when is_number(n), do: n
  defp num0(_), do: 0

  @doc "Cache hit of the last request and of all loaded ones: %{pct, read, prompt, all_pct, all_read, all_prompt, n} or nil."
  def cache_stat(us) do
    vals = us |> Map.values() |> Enum.filter(fn {_, _, p} -> p > 0 end)

    case Enum.max_by(vals, fn {o, _, _} -> o end, fn -> nil end) do
      nil ->
        nil

      {_, read, prompt} ->
        ar = vals |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        ap = vals |> Enum.map(&elem(&1, 2)) |> Enum.sum()

        %{
          pct: round(read * 100 / prompt),
          read: read,
          prompt: prompt,
          all_pct: round(ar * 100 / ap),
          all_read: ar,
          all_prompt: ap,
          n: length(vals)
        }
    end
  end

  @doc false
  # follow-ups sent with After turn that the transcript doesn't show yet (cleared when their row lands)
  def queued(pending) do
    for p <- List.wrap(pending),
        p[:mode] == :follow_up,
        is_binary(p[:text]),
        p[:text] != "",
        pend_state(p) in [:sending, :queued, :delivered],
        do: p
  end

  # session id -> name for the Decisions control, from the inline ask cards (Timeline.cards' `from`)
  def dec_names(cards) do
    for %{_card: :ask, row: row, from: from} <- List.wrap(cards),
        from not in [nil, ""],
        node = g(row, :node) || g(row, :session),
        node != nil,
        into: %{},
        do: {to_string(node), from}
  end

  @doc false
  def job_event?(e) do
    t = to_string(g(e, :type) || "")

    String.starts_with?(t, "subagent.") or String.starts_with?(t, "watch.") or String.starts_with?(t, "job.") or
      t in ~w(session.status session.stopped session.completed)
  end
end
