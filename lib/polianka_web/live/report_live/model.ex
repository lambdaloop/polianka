defmodule PoliankaWeb.ReportLive.Model do
  @moduledoc """
  The report page model (port of the TS hub's `reports.page_model` + `outputs.derive` + `report_page._ctx`):
  a pure function of what `PoliankaWeb.Read.report/2` returns. String keys in (projection rows), atom keys out.
  """

  @light_modes ~w(build ops)
  @key_findings 3
  @conf %{"low" => "low", "med" => "medium", "high" => "high"}
  @reason %{"done" => "done", "blocked" => "blocked", "errored" => "errored", "aborted" => "stopped", "killed" => "killed",
            "fyi" => "fyi", "waiting" => "waiting"}
  @raster ~w(.png .jpg .jpeg .gif .webp .bmp .avif)
  @fig_kinds ~w(image plot figure)

  def status_label(st) do
    %{"needs_you" => "needs you", "errored" => "error", "working" => "working", "waiting_watch" => "waiting on a job",
      "claimed" => "in a terminal", "idle" => "idle", "paused" => "paused", "stopped" => "stopped", "complete" => "complete",
      "waiting_ask" => "needs you"}[st] || st
  end

  @doc "Page model of `raw` (Read.report/2 value) or nil when there is nothing to show."
  def build(raw, nid, seen \\ %{})

  def build(raw, nid, seen) when is_map(raw) do
    rep = get(raw, :report)
    s = get(raw, :node) || %{}
    atts = get(raw, :attachments) || []
    att_by = atts |> Enum.sort_by(&(&1["idx"] || 0)) |> Enum.group_by(& &1["post"])
    posts_all = get(raw, :posts) || []
    post_by = Map.new(posts_all, &{&1["id"], &1})
    allres = (get(raw, :results) || []) |> Enum.sort_by(&{&1["created_at"] || "", &1["id"]}, :desc) |> Enum.map(&result(&1, post_by, att_by))
    res_posts = MapSet.new(allres, & &1["post"])

    posts =
      posts_all
      |> Enum.reject(&MapSet.member?(res_posts, &1["id"]))
      |> Enum.sort_by(&{&1["created_at"] || "", &1["id"]}, :desc)
      |> Enum.map(fn p ->
        a = Map.get(att_by, p["id"], [])
        %{"id" => p["id"], "takeaway" => one(p["takeaway"]), "text" => String.trim(p["text"] || ""), "level" => p["level"],
          "created_at" => p["created_at"], "attachments" => a, "figs" => Enum.filter(a, &fig_kind/1)}
      end)

    results = heads(allres)
    asks = (get(raw, :asks) || []) |> Enum.sort_by(&(&1["created_at"] || ""), :desc) |> Enum.map(&ask/1)
    actions = (get(raw, :intents) || []) |> Enum.sort_by(&{&1["began_at"] || "", &1["id"]}, :desc) |> Enum.map(&action/1)
    commits = derived_commits(raw)
    reported = reported(PoliankaWeb.Read.Timeline.report_rows(nid, get(raw, :reported) || [], posts_all ++ (get(raw, :results) || [])))
    derived_figs0 = derive_figs(allres, posts)

    head =
      cond do
        is_map(rep) ->
          doc = if is_map(rep["report"]), do: rep["report"], else: %{}
          doc = Map.merge(%{"title" => rep["title"], "subtitle" => rep["subtitle"], "result" => rep["result"]}, doc, fn _k, a, b -> b || a end)
          doc = if doc["blocks"] in [nil, []], do: Map.put(doc, "blocks", Enum.map(get(raw, :blocks) || [], &block_of/1)), else: doc
          %{rev: rep["rev"] || 0, updated_at: rep["updated_at"], variant: rep["variant"], doc: doc, fallback: false}

        Enum.any?([results, posts, asks, actions, commits, reported], &(&1 != [])) ->
          stamps = Enum.take(Enum.map(reported, & &1.at), 1) ++ Enum.flat_map([allres, posts], &(&1 |> Enum.take(1) |> Enum.map(fn x -> x["created_at"] end)))
          %{rev: 0, updated_at: Enum.max(Enum.reject(stamps, &is_nil/1), fn -> "" end),
            variant: if(s["mode"] in @light_modes, do: "light", else: "full"),
            doc: %{"result" => fallback_answer(results, reported)}, fallback: true}

        true ->
          nil
      end

    if head, do: model(head, raw, s, nid, results, posts, asks, actions, commits, reported, derived_figs0, allres) |> mark(seen || %{}), else: nil
  end

  def build(_, _, _), do: nil

  defp model(h, raw, s, nid, results, posts, asks, actions, commits0, reported, out_figs, allres) do
    doc = h.doc
    blocks = Enum.filter(doc["blocks"] || [], &is_map/1)
    chg = fn _ -> true end
    changed = MapSet.new(blocks, &(&1["id"]))
    by = fn ks -> Enum.filter(blocks, &(&1["kind"] in ks)) end
    light = (doc["variant"] || h.variant) == "light"
    figs = by.(["figure"]) |> Enum.sort_by(&int(&1["rev"]), :desc)
    key_res = Enum.filter(results, &(&1["key"] in [true, 1] and &1["status"] != "rejected")) |> then(&if(&1 == [], do: Enum.take(results, 1), else: &1))
    fblocks = Enum.map(figs, &fig_block/1)
    fig_blobs = MapSet.new(fblocks, & &1.sha)
    derived_figs = Enum.reject(out_figs, &MapSet.member?(fig_blobs, &1.blob))
    all_blobs = MapSet.new(out_figs, & &1.blob)
    extra_figs = Enum.reject(fblocks, &MapSet.member?(all_blobs, &1.sha))
    now_b = List.first(by.(["now"]))
    own_res = MapSet.new(Enum.flat_map(results, &[&1["id"] | Enum.map(&1["older"], fn x -> x["id"] end)]))
    res_by = Map.new(allres, &{&1["id"], &1})
    claims = by.(["claim"]) |> Enum.reject(&MapSet.member?(own_res, &1["result"])) |> Enum.map(&claim(&1, res_by))
    tables = by.(["table"])
    assumptions = by.(["assumptions"])
    notdone = Enum.flat_map(by.(["notdone"]), &items/1)
    bcommits = Enum.flat_map(by.(["commits"]), &items/1)
    have = Enum.map_join(bcommits, " ", fn i -> if is_map(i), do: "#{i["sha"]} #{i["msg"]}", else: to_string(i) end)
    commits = bcommits ++ Enum.reject(commits0, fn c -> String.contains?(have, String.slice(c["sha"] || "", 0, 7)) or (c["msg"] && String.contains?(have, c["msg"])) end)
    commits = for c <- commits, do: if(is_map(c), do: Map.put(c, "led", led_to(c, results)), else: %{"msg" => to_string(c), "led" => []})
    checks = Enum.filter(get(raw, :checks) || [], &is_map/1)
    commits = attach_checks(commits, checks)
    asks_by = Map.new(get(raw, :asks) || [], &{&1["id"], &1})
    raw = if is_map(raw), do: Map.put(raw, :links, links(raw)), else: raw
    names = Map.new(Enum.filter(get(raw, :sessions) || [], &is_map/1), &{&1["id"], &1["name"] || &1["id"]})
    used_by = (get(raw, :links) || []) |> Enum.group_by(& &1.head)

    decisions =
      for b <- by.(["decision"]) do
        a = asks_by[b["ask"]]
        %{id: b["id"], ask: b["ask"], title: one(b["title"]) || (a && a["takeaway"]) || "a decision", status: (a && a["status"]) || "unknown", rev: int(b["rev"])}
      end

    {devn, notes} = Enum.split_with(by.(["text", "list", "link"]), &(dev_note(&1) != nil))
    devl = fn k -> devn |> Enum.filter(&(dev_note(&1) == k)) |> Enum.flat_map(&note_lines/1) end
    res_line = one(doc["result"])
    res_c = Enum.find(claims, &(res_line && &1.text == res_line && &1.confidence))
    conf = (res_c || Enum.find(claims, & &1.confidence) || %{}) |> Map.get(:confidence)
    key_shown = results != [] and (h.fallback or Enum.any?(results, &(&1["key"] in [true, 1])))
    fitems = (feed_items(posts, results) ++ Enum.map(reported, &PoliankaWeb.ReportCard.item(&1.raw))) |> Enum.sort_by(&{&1.at, &1.id}, :desc)
    pins = pinned_ids(fitems, doc)
    # claims-only (Lili 01:22): evidence → claim, no evidence → note, deploy notices → update rows; the answer cites claims
    ans_ids = answer_ids(doc, fitems)
    {clitems, nitems, fitems} = classify(fitems, ans_ids)
    res_line = res_line || answer_text(ans_ids, clitems)
    shown_res = if key_shown, do: MapSet.new(Enum.flat_map(key_res, &[&1["id"] | Enum.map(&1["older"], fn x -> x["id"] end)])), else: MapSet.new()
    key = claims |> Enum.reject(&(&1.result && MapSet.member?(shown_res, &1.result.id))) |> Enum.take(@key_findings)
    dw = done_when(now_b, get(raw, :task))
    n_dw_done = Enum.count(dw, &(&1["state"] == "done"))
    deploys = deploys(actions)

    chips = %{
      "commits" => {"commits", Enum.count(commits, &(not is_map(&1)))}, "deploys" => {"deploys", length(deploys)}, "asks" => {"asks", length(asks)},
      "actions" => {"actions", length(actions)}, "reports" => {"reports to manager", Enum.count(fitems, &(&1.kind == "report"))},
      "assumptions" => {"assumptions", assumptions |> Enum.map(&length(items(&1))) |> Enum.sum()},
      "notdone" => {"not done", if(clitems != [], do: 0, else: length(notdone))}, "now" => {"done when", 0},
      "findings" => {"findings", length(claims)}, "numbers" => {"numbers", length(tables)}, "notes" => {"notes", length(notes)},
      "open" => {"decisions", length(decisions)}
    }

    order =
      if light, do: ~w(commits deploys asks actions reports assumptions notdone now findings numbers notes open),
      else: ~w(asks actions reports commits deploys assumptions notdone now findings numbers notes open)

    more = for k <- order, {l, n} = chips[k], n not in [0, nil], do: %{id: k, label: l, n: n, amber: k == "notdone"}
    revs = get(raw, :revisions) || []
    disp = PoliankaWeb.Sidebar.disp(s)
    n_open = Enum.count(asks, &(&1.status in [nil, "open"]))
    res_at = result_at(revs, res_line) || h.updated_at
    newest = Enum.max([nil | Enum.map(allres, & &1["created_at"]) ++ Enum.map(commits, & &1["at"])] |> Enum.reject(&(&1 in [nil, ""])), fn -> nil end)
    as_of = Enum.max([h.updated_at, s["last_activity_at"], s["last_turn_at"], newest | Enum.map(reported, & &1.at)] |> Enum.reject(&(&1 in [nil, ""])), fn -> nil end)

    %{
      sid: nid, rev: h.rev, light: light, fallback: h.fallback,
      title: doc["title"] || s["name"] || nid,
      subtitle: doc["subtitle"] || (if s["title"] && s["title"] != s["name"], do: s["title"]),
      result: res_line, updated_at: h.updated_at || "", status: disp,
      state: state_word(disp, n_open, reported |> List.first() |> then(&(&1 && &1.reason))),
      as_of: as_of, result_at: res_at, stale: !!(res_line && res_at && newest && newest > res_at), cost: s["cost_usd"], confidence: conf,
      mode: s["mode"], n_changed: Enum.count(blocks, chg), n_revs: length(revs), revisions: revs,
      figures: fblocks ++ derived_figs, extra_figures: extra_figs,
      cl: for(it <- clitems, do: put_in(it.cl[:used_by], for(l <- used_by[it.id] || [], do: "#{names[l.from] || "a session"} uses v#{l.claim_v}"))),
      notes_l: nitems,
      feed: Enum.reject(fitems, &(&1.id in pins)), pinned: Enum.filter(fitems, &(&1.id in pins)),
      n_feed_posts: Enum.count(fitems, &(&1.kind == "post")), n_feed_results: Enum.count(fitems, &(&1.kind == "result")),
      n_feed_reports: Enum.count(fitems, &(&1.kind == "report")),
      now: now_b && %{doing: one(now_b["doing"]), next: one(now_b["next"]), done_when: dw, n_done: n_dw_done},
      claims: claims, key: key, tables: tables, assumptions: Enum.flat_map(assumptions, &items/1), notdone: notdone,
      commits: commits, checks: checks, done_when: dw, access_now: access_now(dw, get(raw, :worktrees) || []), decisions: decisions, notes: notes, more: more, asks: asks, actions: actions, deploys: deploys,
      reported: reported, blocks: blocks, changed: changed, seen_rev: nil, n_new: 0, footer: footer(raw),
      task: task_line(get(raw, :task)), risks: devl.(:risks), follow: devl.(:follow), change: devl.(:change) |> List.first(), why: devl.(:why) |> List.first()
    }
  end

  @doc """
  The header's state word (spec 1.1): computed from the session status, its open asks and the last
  report reason, never agent-written. Running, Waiting on you, Blocked, Idle, Done, Errored (Stopped
  for a session stopped without a done report).
  """
  def state_word(disp, n_open, reason) do
    cond do
      disp == "needs_you" or n_open > 0 -> "Waiting on you"
      disp == "errored" or (disp in ~w(stopped complete idle paused) and reason == "errored") -> "Errored"
      disp in ~w(working waiting_watch claimed) -> "Running"
      reason == "blocked" -> "Blocked"
      disp == "complete" or (disp == "stopped" and reason == "done") -> "Done"
      disp == "stopped" -> "Stopped"
      true -> "Idle"
    end
  end

  @doc "When the current one line was first set: the oldest revision of the trailing run carrying `line`."
  def result_at(_revs, nil), do: nil

  def result_at(revs, line) do
    revs
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(&int(&1["rev"]), :desc)
    |> Enum.take_while(&(rev_result(&1) == line))
    |> List.last()
    |> then(&(&1 && &1["at"]))
  end

  defp rev_result(r) do
    doc = r["report"]
    doc = if is_binary(doc), do: (case JSON.decode(doc) do {:ok, d} -> d; _ -> %{} end), else: doc
    if is_map(doc), do: one(doc["result"]), else: nil
  end

  @doc """
  US Eastern wall time of an ISO timestamp as "Nov 10 17:18" (R7: times in ET, the zone named once
  per page). No tz database: the US rule (second Sunday of March 2:00 to first Sunday of November 2:00).
  """
  def et(nil), do: nil
  def et(""), do: nil

  def et(iso) do
    case DateTime.from_iso8601(to_string(iso)) do
      {:ok, dt, _} -> fmt_et(dt)
      _ ->
        case NaiveDateTime.from_iso8601(to_string(iso)) do
          {:ok, n} -> fmt_et(DateTime.from_naive!(n, "Etc/UTC"))
          _ -> nil
        end
    end
  end

  defp fmt_et(dt) do
    y = dt.year
    start = DateTime.new!(nth_sunday(y, 3, 2), ~T[07:00:00], "Etc/UTC")
    stop = DateTime.new!(nth_sunday(y, 11, 1), ~T[06:00:00], "Etc/UTC")
    off = if DateTime.compare(dt, start) != :lt and DateTime.compare(dt, stop) == :lt, do: -4, else: -5
    l = DateTime.add(dt, off * 3600, :second)
    mon = ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec) |> Enum.at(l.month - 1)
    "#{mon} #{l.day} #{pad(l.hour)}:#{pad(l.minute)}"
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp nth_sunday(y, m, n) do
    d1 = Date.new!(y, m, 1)
    first = Date.add(d1, rem(7 - Date.day_of_week(d1), 7))
    Date.add(first, 7 * (n - 1))
  end

  @doc """
  No "new since your last visit" marking (Lili removed it everywhere, 97e8e9e): nothing is flagged new
  or changed, whatever the viewer has seen.
  """
  def mark(m, _seen) do
    off = &Map.put(&1, :new, false)
    nochg = &Map.put(&1, :chg, false)

    %{m | changed: MapSet.new(), seen_rev: nil, n_changed: 0, feed: Enum.map(m.feed, off), pinned: Enum.map(m.pinned, off),
      decisions: Enum.map(m.decisions, nochg), claims: Enum.map(m.claims, nochg), key: Enum.map(m.key, nochg), n_new: 0}
  end

  @doc "Is block (map with \"id\") new to this viewer?"
  def chg?(m, b) when is_map(b), do: MapSet.member?(m.changed, b["id"] || b[:id])
  def chg?(_, _), do: false

  @doc "Ids of blocks of `kinds` changed for this viewer."
  def any_chg?(m, kinds), do: Enum.any?(m.blocks, &(&1["kind"] in kinds and MapSet.member?(m.changed, &1["id"])))

  @kind_label %{"now" => "Now", "text" => "Note", "list" => "List", "figure" => "Figure", "table" => "Numbers", "claim" => "Finding",
    "commits" => "Commits", "assumptions" => "Assumptions", "notdone" => "Not done", "decision" => "Decision", "link" => "Link"}

  @doc """
  One revision of the report for the history panel (TS `reports.rev_model`): its blocks as rows
  `%{id, kind, gist, chg}` (chg = changed in that rev), the blocks it removed (`gone`), and prev/next.
  `revs` are `report_revisions` rows (any order); nil when `rev` is unknown.
  """
  def rev_model(revs, rev) do
    revs = revs |> Enum.filter(&is_map/1) |> Enum.sort_by(&int(&1["rev"]))
    nums = Enum.map(revs, &int(&1["rev"]))
    i = Enum.find_index(nums, &(&1 == rev))

    if i do
      r = Enum.at(revs, i)
      prev = if i > 0, do: Enum.at(revs, i - 1)
      cur = rev_blocks(r)
      ids = MapSet.new(cur, & &1["id"])
      changed = MapSet.new(List.wrap(r["changed"]) |> Enum.map(&to_string/1))
      row = fn b -> %{id: b["id"], kind: @kind_label[b["kind"]] || to_string(b["kind"]), gist: gist(b), chg: MapSet.member?(changed, to_string(b["id"]))} end

      %{rev: rev, at: r["at"], note: r["note"], diff_line: r["diff_line"], rows: Enum.map(cur, row),
        gone: if(prev, do: prev |> rev_blocks() |> Enum.reject(&MapSet.member?(ids, &1["id"])) |> Enum.map(row), else: []),
        prev: if(i > 0, do: Enum.at(nums, i - 1)), next: Enum.at(nums, i + 1), latest: List.last(nums)}
    end
  end

  defp rev_blocks(r) do
    doc = r["report"]
    doc = if is_binary(doc), do: (case JSON.decode(doc) do {:ok, d} -> d; _ -> %{} end), else: doc
    if is_map(doc), do: Enum.filter(doc["blocks"] || [], &is_map/1), else: []
  end

  defp gist(b) do
    t = one(b["title"])
    case b["kind"] do
      "now" -> "#{one(b["doing"]) || "—"}#{if b["next"], do: " → next: #{one(b["next"])}"}" <>
        (case b["done_when"] do l when is_list(l) and l != [] -> " · done #{Enum.count(l, &(Polianka.Core.ToolHandler.Report.goal_item(&1)["state"] == "done"))}/#{length(l)}"; _ -> "" end)
      "claim" -> one(b["text"]) || ""
      "figure" -> one(b["caption"]) || "figure"
      "table" -> "#{t || "table"} (#{length(List.wrap(b["rows"]))} rows)"
      "decision" -> t || "decision"
      "link" -> t || to_string(b["href"])
      "text" -> t || String.slice(to_string(b["md"] || b["text"]), 0, 160)
      k ->
        l = List.wrap(b["items"])
        first = case List.first(l) do %{} = x -> x["text"] || x["label"] || ""; x -> to_string(x || "") end
        t || "#{k}: #{length(l)} items#{if first != "", do: " — #{first}"}"
    end
  end

  # ---- pieces

  defp block_of(%{"kind" => nil} = b), do: block_of(Map.delete(b, "kind"))

  defp block_of(b) when not is_map_key(b, "kind") do
    md = [b["title"] && "**#{b["title"]}**", b["text"] || b["md"]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")
    %{"id" => b["block_id"] || b["id"], "kind" => "text", "rev" => b["rev"], "md" => md}
  end

  defp block_of(b) do
    body = if is_map(b["body"]), do: b["body"], else: %{}
    Map.merge(%{"id" => b["block_id"], "kind" => b["kind"], "rev" => b["rev"]}, body)
  end

  defp result(r, post_by, att_by) do
    p = post_by[r["post"]]
    a = Map.get(att_by, r["post"], [])
    st = r["status"]
    word = if st in ["rejected", "superseded"], do: st, else: "accepted"
    Map.merge(r, %{"word" => word, "post_text" => String.trim((p && p["text"]) || ""), "attachments" => a, "figs" => Enum.filter(a, &fig_kind/1)})
  end

  @doc """
  The answer line of a session with no living report: the key claim, else the newest
  claim, else the newest report that states an outcome. Never a waiting or blocked reason.
  """
  def fallback_answer(results, reported) do
    r = Enum.find(results, &(&1["key"] in [true, 1])) || List.first(results)
    rep = Enum.find(reported, &(&1.reason in ["done", "finished", "complete", "result"]))

    cond do
      r -> plain_title(r["claim"])
      rep -> rep.takeaway |> String.split("\n") |> hd()
      true -> nil
    end
  end

  @doc """
  A claim title of one or two plain sentences: no "vN" tag and no trailing run of numbers;
  the full text stays in the popup.
  """
  def plain_title(nil), do: nil

  def plain_title(c) do
    t = c |> to_string() |> String.split("\n") |> hd()
    t = Regex.replace(~r/^\s*v\d{1,2}\b\s*[:·—–-]?\s*/iu, t, "")
    t = Regex.replace(~r/\s*\(v\d{1,2}\)\s*$/iu, t, "")
    first = case Regex.run(~r/^(.{20,}?[.!?;])(\s|$)/u, t) do
      [_, s, _] -> s
      _ -> t
    end
    first = first |> String.trim_trailing(";") |> String.trim()
    if String.length(first) > 150 do
      cut = first |> String.slice(0, 150) |> String.replace(~r/\s+\S*$/u, "")
      cut <> "…"
    else
      first
    end
  end

  @doc """
  The claim view of a result head (spec 1.3): title, detail fields and the version
  list oldest first. Legacy supersede chains read as kind revised, reason "migrated".
  """
  def claim_of(r) do
    d = if is_map(r["detail"]), do: r["detail"], else: %{}
    chain = Enum.reverse([r | r["older"] || []])

    versions =
      for {x, v} <- Enum.with_index(chain, 1) do
        xd = if is_map(x["detail"]), do: x["detail"], else: %{}
        kind = if v > 1, do: xd["version_kind"] || "revised"
        reason = if v > 1, do: xd["reason"] || "migrated"
        %{v: v, at: x["created_at"], kind: kind, reason: reason, claim: one(x["claim"])}
      end

    list = fn k -> d[k] |> List.wrap() |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "")) end
    out? = d["state"] == "ruled_out"

    full = one(r["claim"])
    title = one(d["title"]) || plain_title(full)

    %{title: title, summary: d["summary"] || (if full && title != full, do: full), full: full, method: d["method"], limitations: list.("limitations"),
      ruled_out: list.("ruled_out"), label: d["label"], state: if(out?, do: "ruled_out", else: "current"),
      reason: if(out?, do: d["reason"]), v: length(chain), versions: versions}
  end

  defp heads(results) do
    results = infer_chains(results)
    by_id = Map.new(results, &{&1["id"], &1})
    chain = fn r -> Stream.unfold({r["supersedes"], MapSet.new()}, fn {cur, seen} ->
      if Map.has_key?(by_id, cur) and not MapSet.member?(seen, cur), do: {by_id[cur], {by_id[cur]["supersedes"], MapSet.put(seen, cur)}}, else: nil
    end) |> Enum.to_list() end
    under = results |> Enum.flat_map(chain) |> MapSet.new(& &1["id"])
    for r <- results, not MapSet.member?(under, r["id"]), do: Map.put(r, "older", chain.(r))
  end

  @doc """
  Read-time migration for old sessions: a result whose claim starts with `vN`
  (N >= 2) and names no earlier version is linked to the latest earlier result
  of the same session and series that starts with `v(N-1)` (no such result: it
  starts its own claim, so a "v2" never swallows an unrelated earlier finding),
  as a `revised` version with reason "migrated (vN in text)". Nothing is written.
  """
  def infer_chains(results) do
    sorted = Enum.sort_by(results, &to_string(&1["created_at"]))

    {out, _} =
      Enum.map_reduce(sorted, [], fn r, prev ->
        n = vnum(r["claim"])
        linked? = r["supersedes"] not in [nil, ""] or r["claim_id"] not in [nil, "", r["id"]]
        same = Enum.filter(prev, &(&1["node"] == r["node"] and &1["series"] == r["series"]))

        p = if n && n >= 2 && not linked?, do: Enum.find(same, &(vnum(&1["claim"]) == n - 1))

        r =
          if p do
            d = if is_map(r["detail"]), do: r["detail"], else: %{}
            r |> Map.put("supersedes", p["id"])
            |> Map.put("detail", Map.merge(%{"version_kind" => "revised", "reason" => "migrated (v#{n} in text)"}, d))
          else
            r
          end

        {r, [r | prev]}
      end)

    order = Map.new(Enum.with_index(results), fn {r, i} -> {r["id"], i} end)
    Enum.sort_by(out, &order[&1["id"]])
  end

  defp vnum(c) when is_binary(c) do
    case Regex.run(~r/^\s*v(\d{1,2})\b/i, c) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  defp vnum(_), do: nil

  def bare(nil), do: nil
  def bare(sha), do: sha |> to_string() |> String.replace_prefix("sha256:", "")

  def fig_kind(a) do
    blob = a["blob"]
    mime = String.downcase(a["mime"] || "")
    meta = if is_map(a["meta"]), do: a["meta"], else: %{}

    cond do
      !blob -> nil
      mime != "" and String.starts_with?(mime, "video/") -> "video"
      mime != "" -> if String.starts_with?(mime, "image/") and mime != "image/svg+xml", do: "image"
      a["kind"] == "video" -> "video"
      true ->
        name = String.downcase(meta["name"] || a["name"] || a["local_path"] || "")
        if a["kind"] in @fig_kinds and (name == "" or String.ends_with?(name, @raster)), do: "image"
    end
  end

  defp parts(atts) do
    Enum.reduce(atts, {[], [], 0, []}, fn a, {f, t, o, d} ->
      cond do
        tv = PoliankaWeb.Ptable.attachment_view(a) -> {f, t ++ [tv], o, d}
        k = fig_kind(a) -> {f ++ [Map.merge(a, %{"blob" => bare(a["blob"]), "fig" => k})], t, o, d}
        true -> {f, t, o + if(a["kind"] != "markdown", do: 1, else: 0), d ++ [a]}
      end
    end)
  end

  @doc "Result metrics `%{name => %{value, better?} | number}` as display chips, in name order."
  def metrics(m) when is_map(m) and map_size(m) > 0 do
    for {k, v} <- Enum.sort_by(m, &to_string(elem(&1, 0))), {val, better} = metric_val(v), val != nil do
      %{name: String.replace(to_string(k), "_", " "), text: PoliankaWeb.Ptable.fmt_cell(val, nil),
        arrow: %{"higher" => "↑", "lower" => "↓"}[better]}
    end
  end

  def metrics(_), do: []

  defp metric_val(%{} = v), do: {v["value"], v["better"]}
  defp metric_val(v) when is_number(v) or is_binary(v), do: {v, nil}
  defp metric_val(_), do: {nil, nil}

  def thumb(figs) do
    case Enum.find(figs, &(&1["fig"] == "image")) do
      %{"blob" => b} = a -> %{src: "/blob/#{b}/d/thumb480", full: "/blob/#{b}", view: "/blob/#{b}/d/view1600", caption: a["caption"] || "", video: false}
      nil ->
        case Enum.find(figs, &(&1["fig"] == "video" and &1["preview_blob"])) do
          nil -> nil
          a -> %{src: "/blob/#{bare(a["preview_blob"])}/d/thumb480", full: "/blob/#{a["blob"]}", view: nil, caption: a["caption"] || "", video: true}
        end
    end
  end

  defp fig_block(b) do
    sha = bare(b["blob"])
    kind = if sha, do: fig_kind(%{"blob" => sha, "kind" => "image", "name" => b["attachment"]})
    %{id: b["id"], blob: if(kind == "image", do: sha), file: if(sha && is_nil(kind), do: sha), attachment: b["attachment"],
      caption: one(b["caption"]), made_by: one(b["made_by"]), sha: sha}
  end

  defp derive_figs(allres, posts) do
    rank = fn r -> if r["key"] in [true, 1] and r["status"] != "rejected", do: 0, else: 1 end
    srcs =
      Enum.map(Enum.sort_by(allres, rank), &{"res", &1["id"], &1["claim"], &1["figs"]}) ++
        Enum.map(Enum.sort_by(posts, &if(&1["level"] in ~w(plan scope_change), do: 0, else: 1)), &{"post", &1["id"], &1["takeaway"], &1["figs"]})

    {figs, _} =
      Enum.reduce(srcs, {[], MapSet.new()}, fn {_k, _id, cap, fs}, acc ->
        Enum.reduce(fs, acc, fn a, {l, seen} ->
          b = bare(a["blob"])
          if fig_kind(a) != "image" or MapSet.member?(seen, b), do: {l, seen},
          else: {l ++ [%{blob: b, sha: b, file: nil, attachment: nil, caption: one(a["caption"]) || one(cap), made_by: nil}], MapSet.put(seen, b)}
        end)
      end)

    figs
  end

  @doc """
  Cards for a chat, as feed items with `node` set. The topic manager chat (default): sessions'
  posts with an attachment (claims) and key results (head of each supersede chain); posts without evidence are notes (old milestones too) and show only with `notes: true`.
  `only: nid` (a session's own page): every post and result of that session.
  `all: true`: every result head of the topic (the Overview claims table).
  """
  def chat_items(posts_all, results_all, atts, opts \\ []) do
    only = opts[:only] && to_string(opts[:only])
    mine = fn r -> only == nil or to_string(r["node"] || "") == only end
    posts_all = Enum.filter(posts_all, mine)
    results_all = Enum.filter(results_all, mine)
    att_by = atts |> Enum.filter(&is_map/1) |> Enum.sort_by(&(&1["idx"] || 0)) |> Enum.group_by(& &1["post"])
    post_by = Map.new(posts_all, &{&1["id"], &1})
    allres = Enum.map(results_all, &result(&1, post_by, att_by))
    res_posts = MapSet.new(allres, & &1["post"])
    node = Map.new(posts_all ++ results_all, &{&1["id"], &1["node"]})

    ps =
      for p <- posts_all, only != nil or opts[:notes] == true or Map.get(att_by, p["id"], []) != [], not MapSet.member?(res_posts, p["id"]) do
        a = Map.get(att_by, p["id"], [])
        %{"id" => p["id"], "takeaway" => one(p["takeaway"]), "text" => String.trim(p["text"] || ""), "level" => p["level"],
          "created_at" => p["created_at"], "attachments" => a}
      end

    rs = for r <- heads(allres), r["status"] not in ["superseded", "rejected"], only != nil or opts[:all] == true or r["key"] in [true, 1], do: r
    for it <- feed_items(ps, rs), do: it |> Map.put(:node, node[it.id]) |> then(&Map.put(&1, :upd, update_row(&1)))
  end

  defp feed_items(posts, results) do
    ps =
      for p <- posts do
        {f, t, o, d} = parts(p["attachments"])
        %{id: p["id"], kind: "post", level: p["level"], key: false, at: p["created_at"] || "", takeaway: p["takeaway"], text: p["text"],
          figures: f, tables: t, files: o, docs: d, status: nil, older_items: [], supersedes: 0, metrics: [], confidence: nil}
      end

    rs =
      for r <- results do
        {f, t, o, d} = parts(r["attachments"])
        key = r["key"] in [true, 1] and r["status"] != "rejected"
        %{id: r["id"], kind: "result", level: if(key, do: "key", else: "result"), key: key, at: r["created_at"] || "",
          takeaway: one(r["claim"]), text: r["post_text"], figures: f, tables: t, files: o, docs: d, status: r["word"],
          metrics: metrics(r["metrics"]), confidence: @conf[r["confidence"]],
          supersedes: length(r["older"]), older_items: Enum.map(r["older"], &%{id: &1["id"], claim: one(&1["claim"]), status: &1["word"]}),
          cl: claim_of(r)}
      end

    (ps ++ rs)
    |> Enum.sort_by(&{&1.at, &1.id}, :desc)
    |> Enum.map(fn it ->
      vids = Enum.filter(it.figures, &(&1["fig"] == "video"))
      Map.merge(it, %{vids: vids, imgs: it.figures -- vids, thumb: thumb(it.figures), new: false, deployed: nil})
    end)
  end

  @doc """
  Claims-only mapping at render time (no writes). Returns {claims, notes, rest}:
  a result or post with a figure, video, table or attachment is a claim; one without is a note (a muted
  line); a deploy / hot-reload / restart notice is an update note; a plan post is a note; a rejected result
  is a retracted (ruled-out) claim. Report cards stay in `rest`. Answer claims (cited by the report's
  `answer`, else its pins, else the key results) are the big ones; nothing else ranks claims.
  """
  def classify(items, ans_ids) do
    ans = MapSet.new(ans_ids)

    {cls, notes, rest} =
      Enum.reduce(items, {[], [], []}, fn it, {c, n, r} ->
        cond do
          it.kind not in ["result", "post"] -> {c, n, [it | r]}
          it.kind == "post" and update_post?(it) -> {c, [note(it, "update") | n], r}
          it.kind == "post" and it.level == "plan" -> {c, [note(it, "note") | n], r}
          evidence?(it) or MapSet.member?(ans, it.id) -> {[as_claim(it, MapSet.member?(ans, it.id)) | c], n, r}
          true -> {c, [note(it, "note") | n], r}
        end
      end)

    {Enum.reverse(cls), Enum.reverse(notes), Enum.reverse(rest)}
  end

  def evidence?(it), do: Enum.any?([it[:figures], it[:tables], it[:files], it[:docs]], &(&1 not in [nil, [], 0]))

  @update_re ~r/^\W*(deployed|deploy(ing)?\b|hot[- ]?reload(ed|ing)?|restart(ed|ing)?|ready to hot-reload)/i
  @outline_re ~r/^(.*?)\s*([✓✗])\s*(.*?)\s*\((\d+s)\)$/u
  # a hub action line ("deploy 3a6c597 ✓ healthy (42s)") is an update too, not a claim
  def update_post?(it), do: is_binary(it.takeaway) and (Regex.match?(@update_re, it.takeaway) or Regex.match?(@outline_re, it.takeaway))

  @doc """
  The one-line form of an update post (hub-written deploy / hot-reload / restart): `%{text, bad, n, kind}`, or nil.
  "deploy 3a6c597 ✓ healthy (42s)" reads "deploy 3a6c597 · healthy · 42s"; a ✗ or failure is `bad` (amber).
  """
  def update_row(%{kind: "post", takeaway: t} = it) when is_binary(t) do
    if update_post?(it) do
      kind = t |> String.downcase() |> String.replace(~r/[^a-z ]/u, "") |> String.split() |> List.first() |> to_string()

      case Regex.run(@outline_re, t) do
        [_, title, mark, state, secs] ->
          %{text: Enum.join(Enum.reject([String.trim(title), state, secs], &(&1 == "")), " · "), bad: mark == "✗", n: 1, kind: kind}

        _ ->
          %{text: t, bad: Regex.match?(~r/✗|fail|rolled back/i, t), n: 1, kind: kind}
      end
    end
  end

  def update_row(_), do: nil

  defp note(it, kind), do: %{id: it.id, at: it.at, text: it.takeaway || one(it[:text]) || "", kind: kind, from: it.kind}

  defp as_claim(it, answer?) do
    cl =
      if it.kind == "result" do
        c = it.cl
        if it.status in ["rejected", "retracted"], do: %{c | state: "ruled_out", reason: c.reason || "retracted"}, else: c
      else
        full = one(it.takeaway)
        title = plain_title(full) || full || ""
        body = one(it.text)
        %{title: title, summary: (if full && full != title, do: full) || body, full: full, method: nil, limitations: [], ruled_out: [],
          label: nil, state: "current", reason: nil, v: 1, versions: [], from_post: true}
      end

    %{it | key: answer?} |> Map.put(:cl, cl)
  end

  @doc "Claim ids the answer line cites: report `answer` ids, else pinned results/posts, else key results."
  def answer_ids(doc, items) do
    have = MapSet.new(items, & &1.id)
    pick = fn l -> l |> List.wrap() |> Enum.filter(&(is_binary(&1) and MapSet.member?(have, &1))) end

    cond do
      (a = pick.(doc["answer"])) != [] -> a
      (p = pick.(doc["pin"])) != [] -> p
      true -> items |> Enum.filter(&(&1.kind == "result" and &1.key)) |> Enum.map(& &1.id)
    end
  end

  @doc "When the report has no written result line: the cited claims' titles."
  def answer_text(ids, claims) do
    t = for id <- ids, c = Enum.find(claims, &(&1.id == id)), do: c.cl.title
    if t != [], do: Enum.join(t, " · ")
  end

  defp pinned_ids(items, doc) do
    have = MapSet.new(items, & &1.id)
    pin = (doc["pin"] || []) |> List.wrap() |> Enum.filter(&(is_binary(&1) and MapSet.member?(have, &1))) |> Enum.take(3)
    if pin != [], do: pin, else: items |> Enum.filter(&(&1.kind == "result" and &1.key)) |> Enum.map(& &1.id) |> Enum.take(3)
  end

  defp claim(b, res_by) do
    lab = b["label"] || "observed"
    rid = b["result"]

    rs =
      cond do
        !rid -> nil
        r = res_by[rid] -> %{id: rid, status: r["status"], word: r["word"]}
        true -> %{id: rid, status: "unknown", word: "result not on the hub yet"}
      end

    %{id: b["id"], text: one(b["text"]), label: lab, mark: if(lab in ~w(inferred speculative), do: lab),
      confidence: @conf[b["confidence"]], evidence: Enum.filter(b["evidence"] || [], &is_map/1), result: rs}
  end

  defp ask(a) do
    ans = a["answer"]
    opts = if is_list(a["options"]), do: a["options"], else: []

    text =
      cond do
        a["status"] == "cancelled" -> "cancelled" <> if(a["cancel_reason"], do: ": #{a["cancel_reason"]}", else: "")
        a["status"] != "answered" or not is_map(ans) -> ""
        true ->
          lab = ans["option"] && Enum.find_value(opts, ans["option"], &(is_map(&1) and &1["id"] == ans["option"] && (&1["label"] || &1["id"])))
          [lab, ans["text"]] |> Enum.reject(&is_nil/1) |> Enum.map_join(" · ", &to_string/1)
      end

    body = if is_map(a["body"]), do: a["body"]["text"] || a["body"]["md"], else: a["body"]
    %{id: a["id"], takeaway: a["takeaway"], status: a["status"], answer: text, body: body, created_at: a["created_at"], by: nil}
  end

  defp action(r) do
    det = if is_map(r["details"]), do: r["details"], else: %{}
    ex = if is_map(r["extracted"]), do: r["extracted"], else: %{}
    %{id: r["id"], action: r["action"], name: det["action"] || r["action"], args: if(is_map(det["args"]), do: det["args"], else: %{}),
      summary: String.slice(one(r["summary"] || r["cmd"]) || "", 0, 200), outcome: r["outcome"] || "running", extracted: ex,
      began_at: r["began_at"], ended_at: r["ended_at"]}
  end

  defp deploys(actions) do
    for a <- actions, a.name == "deploy", ref = a.args["ref"] do
      secs =
        with {:ok, t0, _} <- DateTime.from_iso8601(a.began_at || ""), {:ok, t1, _} <- DateTime.from_iso8601(a.ended_at || ""),
             d when d >= 0 <- DateTime.diff(t1, t0), do: d, else: (_ -> nil)

      %{id: a.id, ref: to_string(ref), target: to_string(a.args["target"] || "both"), outcome: a.outcome, at: a.began_at || "", secs: secs}
    end
  end

  defp derived_commits(raw) do
    git = PoliankaWeb.ReportLive.Git.commits(get(raw, :worktrees))
    have = MapSet.new(git, &String.slice(&1["sha"], 0, 7))
    git ++ Enum.reject(hub_commits(raw), &MapSet.member?(have, String.slice(&1["sha"] || "", 0, 7)))
  end

  @doc """
  Each commit gets the test runs since the commit before it (`"checks"`, newest first): the runs that
  checked the change before it was committed (spec 8.7). Commits without a time get none.
  """
  def attach_checks(commits, checks) do
    ts = fn x -> case DateTime.from_iso8601(to_string(x)) do {:ok, d, _} -> DateTime.to_unix(d, :millisecond); _ -> nil end end
    cks = for c <- checks, t = ts.(c["at"]), do: {t, c}

    {out, _} =
      commits
      |> Enum.with_index()
      |> Enum.sort_by(fn {c, i} -> {ts.(c["at"]) || 0, -i} end)
      |> Enum.map_reduce(nil, fn {c, i}, prev ->
        case ts.(c["at"]) do
          nil -> {{i, Map.put(c, "checks", [])}, prev}
          t -> {{i, Map.put(c, "checks", for({ct, ck} <- cks, ct <= t and (prev == nil or ct > prev), do: ck))}, t}
        end
      end)

    out |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  @doc "Claims (result heads) whose provenance, detail or text names the commit's sha (7+ chars)."
  def led_to(c, results) do
    s7 = String.slice(to_string(c["sha"]), 0, 7)
    if String.length(s7) < 7, do: [],
      else: for(r <- results, String.contains?(inspect(Map.take(r, ~w(provenance detail claim evidence post_text))), s7), do: one(r["claim"]))
  end

  defp hub_commits(raw) do
    ws = for w <- get(raw, :worktrees) || [], w["last_commit_sha"], do: %{"sha" => w["last_commit_sha"], "msg" => "worktree #{w["name"]}", "at" => w["updated_at"]}
    gs = for g <- get(raw, :build_gates) || [], g["commit"], do: %{"sha" => g["commit"], "msg" => g["ref"], "at" => g["updated_at"]}
    Enum.uniq_by(ws ++ gs, &(String.slice(&1["sha"] || "", 0, 7)))
  end

  defp reported(evs) do
    for p <- evs, tk = String.trim(to_string(p["takeaway"] || "")), tk != "" do
      d = p["duration_s"]
      r = p["reason"] || "report"
      %{at: p["at"], reason: r, label: @reason[r] || String.replace(to_string(r), "_", " "), takeaway: tk, cost: p["cost_usd"],
        dur_min: if(is_number(d), do: round(d / 60)), raw: p}
    end
  end

  @doc """
  Last chat messages: [%{you, note, text, ts}]. User rows go through the session page's
  `Notes.user_split`, so harness notices (background tasks, presence refreshes, [polianka] lines)
  become muted `note` lines and only Lili's own text stays a "you" bubble.
  """
  def chat(raw) do
    for e <- get(raw, :chat) || [], body = if(is_map(e["body"]), do: e["body"], else: %{}),
        text = to_string(body["text"] || e["text"] || ""), String.trim(text) != "",
        m <- chat_rows(e["kind"] == "user", text, body, e["entry_id"] || e["id"], e["ts"] || body["ts"]) do
      m
    end
  end

  defp chat_rows(false, text, _body, _id, ts), do: [%{you: false, note: false, text: text, ts: ts}]

  defp chat_rows(true, text, body, id, ts) do
    {notes, rest} = PoliankaWeb.SessionLive.Notes.user_split(text, body, id)
    ns = for n <- notes, s = one(n[:summary] || n[:label]), do: %{you: false, note: true, text: s, ts: ts}
    if String.trim(rest) == "", do: ns, else: ns ++ [%{you: true, note: false, text: rest, ts: ts}]
  end

  @doc "Nav position: this report among the topic's sessions that have one, sidebar order."
  def nav(raw, nid) do
    ss = get(raw, :sessions) || []
    mgr = Enum.find_value(ss, &(&1["is_root"] in [1, true] && &1["id"]))

    order =
      try do
        %{id: get(raw, :topic)} |> PoliankaWeb.Sidebar.model_topic(mgr, ss) |> Map.get(:kids, []) |> PoliankaWeb.Sidebar.flatten() |> Enum.map(& &1.id)
      rescue
        _ -> ss |> Enum.sort_by(&(&1["created_at"] || "")) |> Enum.map(& &1["id"])
      end

    have = MapSet.new(get(raw, :reports) || [])
    seq = Enum.filter(order, &(MapSet.member?(have, &1) or &1 == nid)) |> Enum.reject(&(&1 == mgr))
    seq = if seq == [], do: [nid], else: seq
    i = Enum.find_index(seq, &(&1 == nid)) || 0
    %{i: i + 1, n: length(seq), prev: if(i > 0, do: Enum.at(seq, i - 1)), next: Enum.at(seq, i + 1)}
  end

  # ---- utils

  defp items(b), do: if(is_list(b["items"]), do: b["items"], else: [])
  defp int(v) when is_integer(v), do: v
  defp int(_), do: 0
  def one(nil), do: nil
  def one(v) when is_binary(v) or is_number(v) or is_atom(v),
    do: v |> to_string() |> String.split() |> Enum.join(" ") |> then(&if(&1 == "", do: nil, else: &1))
  # ledger fields and agent-written blocks sometimes hold maps or lists: take their text, never crash the page
  def one(%{} = m), do: one(m["text"] || m["summary"] || m["title"] || m["reason"])
  def one(l) when is_list(l), do: l |> Enum.map(&one/1) |> Enum.reject(&is_nil/1) |> Enum.join("; ") |> one()
  def one(_), do: nil
  @doc """
  Footer blocks of the report (spec 1.5, 2.1): `choices` (ledger agreements and assumptions this session made plus
  its answered asks, newest first), `connected` (the session that started it and the ones it started), `problems`
  (failed watches and actions, an errored session, each with its resolution) and `compute` (job and watch counts).
  """
  def footer(raw) do
    node = get(raw, :node) || %{}
    nid = node["id"]
    led = Enum.filter(get(raw, :ledger) || [], &is_map/1)
    qids = MapSet.new(led, & &1["qid"])

    choices =
      (for e <- led, e["status"] not in ~w(superseded rejected expired) do
         who = cond do
           e["type"] == "agreement" -> "you"
           e["status"] in ~w(confirmed active) and e["by_kind"] == "human" -> "you"
           e["status"] == "reverted" -> "withdrawn"
           true -> "assumed"
         end
         %{at: e["ts"], text: one(e["text"]) || "", why: one(e["why"]), who: who, id: e["id"]}
       end) ++
        (for a <- get(raw, :asks) || [], a["status"] == "answered", not MapSet.member?(qids, a["id"]),
             # approvals and irreversible-action cards are permissions, not choices (they read as raw paths)
             not PoliankaWeb.InboxLive.approval?(a), not PoliankaWeb.InboxLive.irreversible?(a) do
           x = ask(a)
           %{at: a["closed_at"] || a["created_at"], text: "#{one(a["takeaway"])} → #{x.answer}", why: nil, who: "you", id: a["id"]}
         end)

    sessions = Enum.filter(get(raw, :sessions) || [], &is_map/1)
    name = fn s -> s["name"] || s["title"] || s["id"] end

    connected =
      (case Enum.find(sessions, &(&1["id"] == node["parent"] and node["parent"] != nil)) do
         nil -> []
         p -> [%{rel: "started by", name: name.(p), id: p["id"]}]
       end) ++
        for(s <- sessions, nid != nil and s["parent"] == nid, do: %{rel: "started", name: name.(s), id: s["id"]})

    lk = links(raw)
    sname = fn id -> (s = Enum.find(sessions, &(&1["id"] == id))) && name.(s) || "a session" end
    connected =
      connected ++
        for(l <- lk, nid != nil and l.from == nid, do: %{rel: "uses", name: "#{l.title} v#{l.claim_v} · #{sname.(l.to)}", id: l.to}) ++
        for(l <- lk, nid != nil and l.to == nid, do: %{rel: "used by", name: "#{sname.(l.from)} (v#{l.claim_v} of #{l.title})", id: l.from})

    watches = Enum.filter(get(raw, :watches) || [], &is_map/1)
    intents = Enum.filter(get(raw, :intents) || [], &is_map/1)

    problems =
      (for w <- watches, w["state"] in ~w(failed expired) do
         %{at: w["ended_at"] || w["updated_at"], text: "#{w["title"] || w["name"]} #{w["state"]}", res: one(w["end_reason"] || w["last_digest"])}
       end) ++
        (for r <- intents, r["outcome"] == "failed" do
           %{at: r["ended_at"] || r["began_at"], text: "#{r["action"]} failed: #{String.slice(one(r["summary"] || r["cmd"]) || "", 0, 120)}", res: one(r["note"])}
         end) ++
        if(node["status_reason"] == "errored" or node["status"] == "errored" or node["last_turn_outcome"] == "errored",
          do: [%{at: node["last_turn_at"] || node["updated_at"], text: "turn errored",
                 res: if(node["status"] in ~w(working idle done complete), do: "recovered", else: nil)}],
          else: []) ++
        for(l <- lk, nid != nil and l.from == nid, PoliankaWeb.ReportLive.Links.stale?(l),
          do: %{at: l.at, text: PoliankaWeb.ReportLive.Links.stale_line(l), res: "from #{sname.(l.to)}"})

    jobs = watches |> Enum.map(fn w -> s = if is_map(w["spec"]), do: w["spec"], else: %{}; length(List.wrap(s["jobs"])) end) |> Enum.sum()
    subs = Enum.count(intents, &(&1["action"] == "compute_submit"))
    compute = %{jobs: max(jobs, subs), watches: length(watches), running: Enum.count(watches, &(&1["state"] in ~w(armed running)))}

    %{choices: Enum.sort_by(choices, &(&1.at || ""), :desc), connected: connected,
      problems: Enum.sort_by(problems, &(&1.at || ""), :desc), compute: compute}
  end

  @doc "This topic's `uses` links (spec 1.6), from the topic-wide results and posts in raw."
  def links(raw), do: get(raw, :links) || PoliankaWeb.ReportLive.Links.uses(get(raw, :topic_results) || [], get(raw, :topic_posts) || [])

  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil

  @doc """
  Done-when items (spec 1.2): the report's now block, else the spawn card's list as open items.
  `[%{"text", "state", "need", "note", "evidence"}]`.
  """
  def done_when(now_b, task) do
    l = (is_map(now_b) && now_b["done_when"]) || []
    l = if l == [] and is_map(task), do: List.wrap(task["done_when"]), else: l
    l |> List.wrap() |> Enum.map(&Polianka.Core.ToolHandler.Report.goal_item/1) |> Enum.reject(&(&1["text"] == ""))
  end

  @doc """
  "Access now" (spec 1.2): what the open done-when items still need. `nil` when no open item names a need.
  """
  def access_now(dw, worktrees) do
    needs = dw |> Enum.filter(&(&1["state"] == "open")) |> Enum.map(& &1["need"]) |> MapSet.new()
    repos = worktrees |> Enum.filter(&is_map/1) |> Enum.map(&PoliankaWeb.ReportLive.Git.repo_of/1) |> Enum.reject(&is_nil/1) |> Enum.map(&Path.basename/1) |> Enum.uniq()

    parts =
      ["read"] ++
        if(MapSet.member?(needs, "run"), do: ["jobs"], else: []) ++
        if(MapSet.member?(needs, "land"), do: [if(repos == [], do: "commits", else: "commits to " <> Enum.join(repos, ", "))], else: []) ++
        if(MapSet.member?(needs, "deploy"), do: ["deploy"], else: [])

    if MapSet.size(MapSet.delete(needs, nil)) == 0, do: nil, else: Enum.join(parts, " · ")
  end
  # agent-written Development lists (spec 1.4): a text or list note titled Risks, Follow-ups, Change or Why
  @doc false
  def dev_note(b) when is_map(b) do
    t = String.downcase(String.trim(to_string(b["title"] || "")))

    cond do
      String.starts_with?(t, "risk") -> :risks
      String.starts_with?(t, "follow") -> :follow
      String.starts_with?(t, "change") -> :change
      t == "why" -> :why
      true -> nil
    end
  end

  def dev_note(_), do: nil

  defp note_lines(%{"kind" => "list"} = b), do: for(x <- List.wrap(b["items"]), s = note_text(x), s != "", do: s)
  defp note_lines(b), do: [note_text(b["md"] || b["text"])] |> Enum.reject(&(&1 == ""))
  defp note_text(x) when is_binary(x), do: String.trim(x)
  defp note_text(%{"text" => t}), do: note_text(t)
  defp note_text(%{"label" => t}), do: note_text(t)
  defp note_text(_), do: ""

  # "Asked <time>: <first line of the task>" for the header (spec 2.1)
  @doc false
  def task_line(%{"task" => t} = task) when is_binary(t) do
    case PoliankaWeb.SessionLive.Components.goal_line(t) do
      nil -> nil
      l -> %{text: l, at: task["at"]}
    end
  end

  def task_line(_), do: nil
end
