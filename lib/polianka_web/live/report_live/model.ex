defmodule PoliankaWeb.ReportLive.Model do
  @moduledoc """
  The report page model (port of the TS hub's `reports.page_model` + `outputs.derive` + `report_page._ctx`):
  a pure function of what `PoliankaWeb.Read.report/2` returns. String keys in (projection rows), atom keys out.
  """

  alias PoliankaWeb.ReportLive.Model.{Dev, Feed, Footer, Revs, Util}

  # sessions that change something (code, jobs, data) get the light report; read-only ones the full one
  @light_families ~w(build ops)
  @key_findings 3

  def status_label(st) do
    %{
      "needs_you" => "needs you",
      "errored" => "error",
      "working" => "working",
      "waiting_watch" => "waiting on a job",
      "claimed" => "in a terminal",
      "idle" => "idle",
      "paused" => "paused",
      "stopped" => "stopped",
      "complete" => "complete",
      "waiting_ask" => "needs you"
    }[st] || st
  end

  @doc "Page model of `raw` (Read.report/2 value) or nil when there is nothing to show."
  def build(raw, nid, seen \\ %{})

  def build(raw, nid, seen) when is_map(raw) do
    rep = Util.get(raw, :report)
    s = Util.get(raw, :node) || %{}
    atts = Util.get(raw, :attachments) || []
    att_by = atts |> Enum.sort_by(&(&1["idx"] || 0)) |> Enum.group_by(& &1["post"])
    posts_all = Util.get(raw, :posts) || []
    post_by = Map.new(posts_all, &{&1["id"], &1})

    allres = all_results(raw, post_by, att_by)
    res_posts = MapSet.new(allres, & &1["post"])

    posts = plain_posts(posts_all, res_posts, att_by)

    results = Feed.heads(allres)
    asks = (Util.get(raw, :asks) || []) |> Enum.sort_by(&(&1["created_at"] || ""), :desc) |> Enum.map(&Footer.ask/1)

    actions = actions_of(raw)
    commits = Dev.derived_commits(raw)
    reported = reported_of(raw, nid, posts_all)
    derived_figs0 = Feed.derive_figs(allres, posts)

    head = page_head(raw, rep, s, [results, posts, asks, actions, commits, reported], allres)

    if head,
      do:
        model(head, raw, s, nid, results, posts, asks, actions, commits, reported, derived_figs0, allres)
        |> mark(seen || %{}),
      else: nil
  end

  def build(_, _, _), do: nil

  defp page_head(raw, rep, _s, _parts, _allres) when is_map(rep), do: rep_head(raw, rep)

  defp page_head(_raw, _rep, s, [results, posts, _, _, _, reported] = parts, allres) do
    if Enum.any?(parts, &(&1 != [])), do: fallback_head(s, results, allres, posts, reported), else: nil
  end

  defp all_results(raw, post_by, att_by) do
    (Util.get(raw, :results) || [])
    |> Enum.sort_by(&{&1["created_at"] || "", &1["id"]}, :desc)
    |> Enum.map(&Feed.result(&1, post_by, att_by))
  end

  defp actions_of(raw) do
    (Util.get(raw, :intents) || [])
    |> Enum.sort_by(&{&1["began_at"] || "", &1["id"]}, :desc)
    |> Enum.map(&Dev.action/1)
  end

  defp reported_of(raw, nid, posts_all) do
    Dev.reported(
      PoliankaWeb.Read.Timeline.report_rows(
        nid,
        Util.get(raw, :reported) || [],
        posts_all ++ (Util.get(raw, :results) || [])
      )
    )
  end

  # no report row yet: a head derived from the session's own results, posts and reported work
  defp fallback_head(s, results, allres, posts, reported) do
    stamps =
      Enum.take(Enum.map(reported, & &1.at), 1) ++
        Enum.flat_map([allres, posts], &(&1 |> Enum.take(1) |> Enum.map(fn x -> x["created_at"] end)))

    %{
      rev: 0,
      updated_at: Enum.max(Enum.reject(stamps, &is_nil/1), fn -> "" end),
      variant: if(Polianka.Settings.family_of_row(s) in @light_families, do: "light", else: "full"),
      doc: %{"result" => Feed.fallback_answer(results, reported)},
      fallback: true
    }
  end

  defp plain_posts(posts_all, res_posts, att_by) do
    posts_all
    |> Enum.reject(&MapSet.member?(res_posts, &1["id"]))
    |> Enum.sort_by(&{&1["created_at"] || "", &1["id"]}, :desc)
    |> Enum.map(fn p ->
      a = Map.get(att_by, p["id"], [])

      %{
        "id" => p["id"],
        "node" => p["node"],
        "takeaway" => Util.one(p["takeaway"]),
        "text" => String.trim(p["text"] || ""),
        "level" => p["level"],
        "created_at" => p["created_at"],
        "attachments" => a,
        "figs" => Enum.filter(a, &Feed.fig_kind/1)
      }
    end)
  end

  defp rep_head(raw, rep) do
    doc = if is_map(rep["report"]), do: rep["report"], else: %{}

    doc =
      Map.merge(%{"title" => rep["title"], "subtitle" => rep["subtitle"], "result" => rep["result"]}, doc, fn _k,
                                                                                                              a,
                                                                                                              b ->
        b || a
      end)

    doc =
      if doc["blocks"] in [nil, []],
        do: Map.put(doc, "blocks", Enum.map(Util.get(raw, :blocks) || [], &block_of/1)),
        else: doc

    %{rev: rep["rev"] || 0, updated_at: rep["updated_at"], variant: rep["variant"], doc: doc, fallback: false}
  end

  defp model(h, raw, s, nid, results, posts, asks, actions, commits0, reported, out_figs, allres) do
    doc = h.doc
    raw = Map.put(raw, :links, Footer.links(raw))

    %{
      h: h,
      raw: raw,
      s: s,
      nid: nid,
      doc: doc,
      blocks: Enum.filter(doc["blocks"] || [], &is_map/1),
      results: results,
      posts: posts,
      asks: asks,
      actions: actions,
      commits0: commits0,
      reported: reported,
      out_figs: out_figs,
      allres: allres,
      light: (doc["variant"] || h.variant) == "light"
    }
    |> with_figures()
    |> with_claims()
    |> with_commits()
    |> with_notes()
    |> with_feed()
    |> with_more()
    |> with_times()
    |> then(&Map.merge(head_fields(&1), body_fields(&1)))
  end

  defp by(c, kinds), do: Enum.filter(c.blocks, &(&1["kind"] in kinds))

  defp with_figures(c) do
    figs = by(c, ["figure"]) |> Enum.sort_by(&Util.int(&1["rev"]), :desc)
    fblocks = Enum.map(figs, &Feed.fig_block/1)
    fig_blobs = MapSet.new(fblocks, & &1.sha)
    all_blobs = MapSet.new(c.out_figs, & &1.blob)
    derived = Enum.reject(c.out_figs, &MapSet.member?(fig_blobs, &1.blob))
    extra = Enum.reject(fblocks, &MapSet.member?(all_blobs, &1.sha))
    Map.merge(c, %{figures: fblocks ++ derived, extra_figures: extra})
  end

  defp with_claims(c) do
    results = c.results
    own_res = MapSet.new(Enum.flat_map(results, &[&1["id"] | Enum.map(&1["older"], fn x -> x["id"] end)]))
    res_by = Map.new(c.allres, &{&1["id"], &1})

    claims =
      by(c, ["claim"]) |> Enum.reject(&MapSet.member?(own_res, &1["result"])) |> Enum.map(&Feed.claim(&1, res_by))

    key_res =
      Enum.filter(results, &(&1["key"] in [true, 1] and &1["status"] != "rejected"))
      |> then(&if(&1 == [], do: Enum.take(results, 1), else: &1))

    key_shown = results != [] and (c.h.fallback or Enum.any?(results, &(&1["key"] in [true, 1])))

    shown_res =
      if key_shown,
        do: MapSet.new(Enum.flat_map(key_res, &[&1["id"] | Enum.map(&1["older"], fn x -> x["id"] end)])),
        else: MapSet.new()

    key = claims |> Enum.reject(&(&1.result && MapSet.member?(shown_res, &1.result.id))) |> Enum.take(@key_findings)
    Map.merge(c, %{claims: claims, key: key})
  end

  defp with_commits(c) do
    bcommits = Enum.flat_map(by(c, ["commits"]), &Util.items/1)
    have = Enum.map_join(bcommits, " ", fn i -> if is_map(i), do: "#{i["sha"]} #{i["msg"]}", else: to_string(i) end)

    extra =
      Enum.reject(c.commits0, fn x ->
        String.contains?(have, String.slice(x["sha"] || "", 0, 7)) or (x["msg"] && String.contains?(have, x["msg"]))
      end)

    commits =
      for x <- bcommits ++ extra,
          do:
            if(is_map(x), do: Map.put(x, "led", Dev.led_to(x, c.results)), else: %{"msg" => to_string(x), "led" => []})

    checks = Enum.filter(Util.get(c.raw, :checks) || [], &is_map/1)
    Map.merge(c, %{commits: Dev.attach_checks(commits, checks), checks: checks})
  end

  defp with_notes(c) do
    asks_by = Map.new(Util.get(c.raw, :asks) || [], &{&1["id"], &1})
    now_b = List.first(by(c, ["now"]))
    {devn, notes} = Enum.split_with(by(c, ["text", "list", "link"]), &(Dev.dev_note(&1) != nil))
    devl = fn k -> devn |> Enum.filter(&(Dev.dev_note(&1) == k)) |> Enum.flat_map(&Dev.note_lines/1) end

    decisions =
      for b <- by(c, ["decision"]) do
        a = asks_by[b["ask"]]

        %{
          id: b["id"],
          ask: b["ask"],
          title: Util.one(b["title"]) || (a && a["takeaway"]) || "a decision",
          status: (a && a["status"]) || "unknown",
          rev: Util.int(b["rev"])
        }
      end

    Map.merge(c, %{
      now_b: now_b,
      dw: Dev.done_when(now_b, Util.get(c.raw, :task)),
      decisions: decisions,
      notes: notes,
      tables: by(c, ["table"]),
      assumptions: by(c, ["assumptions"]),
      notdone: Enum.flat_map(by(c, ["notdone"]), &Util.items/1),
      risks: devl.(:risks),
      follow: devl.(:follow),
      change: devl.(:change) |> List.first(),
      why: devl.(:why) |> List.first()
    })
  end

  defp with_feed(c) do
    doc = c.doc
    res_line = Util.one(doc["result"])
    res_c = Enum.find(c.claims, &(res_line && &1.text == res_line && &1.confidence))
    conf = (res_c || Enum.find(c.claims, & &1.confidence) || %{}) |> Map.get(:confidence)

    fitems =
      (Feed.feed_items(c.posts, c.results) ++ Enum.map(c.reported, &PoliankaWeb.ReportCard.item(&1.raw)))
      |> Enum.sort_by(&{&1.at, &1.id}, :desc)

    pins = Feed.pinned_ids(fitems, doc)

    # claims-only (Lili 01:22): evidence → claim, no evidence → note, deploy notices → update rows; the answer cites claims
    ans_ids = Feed.answer_ids(doc, fitems)
    {clitems, nitems, fitems} = Feed.classify(fitems, ans_ids)
    res_line = res_line || Feed.answer_text(ans_ids, clitems)
    Map.merge(c, %{result: res_line, confidence: conf, pins: pins, clitems: clitems, nitems: nitems, fitems: fitems})
  end

  defp with_more(c) do
    deploys = Dev.deploys(c.actions)
    n = fn kind -> Enum.count(c.fitems, &(&1.kind == kind)) end

    chips = %{
      "commits" => {"commits", Enum.count(c.commits, &(not is_map(&1)))},
      "deploys" => {"deploys", length(deploys)},
      "asks" => {"asks", length(c.asks)},
      "actions" => {"actions", length(c.actions)},
      "reports" => {"reports to manager", n.("report")},
      "assumptions" => {"assumptions", c.assumptions |> Enum.map(&length(Util.items(&1))) |> Enum.sum()},
      "notdone" => {"not done", if(c.clitems != [], do: 0, else: length(c.notdone))},
      "now" => {"done when", 0},
      "findings" => {"findings", length(c.claims)},
      "numbers" => {"numbers", length(c.tables)},
      "notes" => {"notes", length(c.notes)},
      "open" => {"decisions", length(c.decisions)}
    }

    order =
      if c.light,
        do: ~w(commits deploys asks actions reports assumptions notdone now findings numbers notes open),
        else: ~w(asks actions reports commits deploys assumptions notdone now findings numbers notes open)

    more = for k <- order, {l, n} = chips[k], n not in [0, nil], do: %{id: k, label: l, n: n, amber: k == "notdone"}
    Map.merge(c, %{deploys: deploys, more: more})
  end

  defp with_times(c) do
    revs = Util.get(c.raw, :revisions) || []
    disp = PoliankaWeb.Sidebar.disp(c.s)
    n_open = Enum.count(c.asks, &(&1.status in [nil, "open"]))
    res_at = Revs.result_at(revs, c.result) || c.h.updated_at

    newest =
      Enum.max(
        [nil | Enum.map(c.allres, & &1["created_at"]) ++ Enum.map(c.commits, & &1["at"])]
        |> Enum.reject(&(&1 in [nil, ""])),
        fn -> nil end
      )

    stamps = [c.h.updated_at, c.s["last_activity_at"], c.s["last_turn_at"], newest | Enum.map(c.reported, & &1.at)]
    as_of = Enum.max(stamps |> Enum.reject(&(&1 in [nil, ""])), fn -> nil end)
    last_reason = c.reported |> List.first() |> then(&(&1 && &1.reason))

    Map.merge(c, %{
      revs: revs,
      disp: disp,
      as_of: as_of,
      result_at: res_at,
      state: state_word(disp, n_open, last_reason),
      stale: !!(c.result && res_at && newest && newest > res_at)
    })
  end

  defp head_fields(c) do
    s = c.s

    %{
      sid: c.nid,
      rev: c.h.rev,
      light: c.light,
      fallback: c.h.fallback,
      title: c.doc["title"] || s["name"] || c.nid,
      subtitle: c.doc["subtitle"] || if(s["title"] && s["title"] != s["name"], do: s["title"]),
      result: c.result,
      updated_at: c.h.updated_at || "",
      status: c.disp,
      state: c.state,
      as_of: c.as_of,
      result_at: c.result_at,
      stale: c.stale,
      cost: s["cost_usd"],
      confidence: c.confidence,
      mode: Polianka.Settings.family_of_row(s),
      n_changed: length(c.blocks),
      n_revs: length(c.revs),
      revisions: c.revs,
      figures: c.figures,
      extra_figures: c.extra_figures,
      cl: claims_used_by(c),
      notes_l: c.nitems,
      feed: Enum.reject(c.fitems, &(&1.id in c.pins)),
      pinned: Enum.filter(c.fitems, &(&1.id in c.pins)),
      n_feed_posts: Enum.count(c.fitems, &(&1.kind == "post")),
      n_feed_results: Enum.count(c.fitems, &(&1.kind == "result")),
      n_feed_reports: Enum.count(c.fitems, &(&1.kind == "report")),
      reports: Enum.filter(c.fitems, &(&1.kind == "report")),
      now: now_line(c)
    }
  end

  # each claim item with the sessions that use it ("<name> uses v<n>")
  defp claims_used_by(c) do
    names = Map.new(Enum.filter(Util.get(c.raw, :sessions) || [], &is_map/1), &{&1["id"], &1["name"] || &1["id"]})
    used_by = (Util.get(c.raw, :links) || []) |> Enum.group_by(& &1.head)

    for(
      it <- c.clitems,
      do:
        put_in(
          it.cl[:used_by],
          for(l <- used_by[it.id] || [], do: "#{names[l.from] || "a session"} uses v#{l.claim_v}")
        )
    )
  end

  defp now_line(c) do
    c.now_b &&
      %{
        doing: Util.one(c.now_b["doing"]),
        next: Util.one(c.now_b["next"]),
        done_when: c.dw,
        n_done: Enum.count(c.dw, &(&1["state"] == "done"))
      }
  end

  defp body_fields(c) do
    %{
      claims: c.claims,
      key: c.key,
      tables: c.tables,
      assumptions: Enum.flat_map(c.assumptions, &Util.items/1),
      notdone: c.notdone,
      commits: c.commits,
      checks: c.checks,
      done_when: c.dw,
      access_now: Dev.access_now(c.dw, Util.get(c.raw, :worktrees) || []),
      decisions: c.decisions,
      notes: c.notes,
      more: c.more,
      asks: c.asks,
      actions: c.actions,
      deploys: c.deploys,
      reported: c.reported,
      blocks: c.blocks,
      changed: MapSet.new(c.blocks, & &1["id"]),
      seen_rev: nil,
      n_new: 0,
      footer: Footer.footer(c.raw),
      task: Dev.task_line(Util.get(c.raw, :task)),
      risks: c.risks,
      follow: c.follow,
      change: c.change,
      why: c.why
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

  @doc """
  No "new since your last visit" marking (Lili removed it everywhere, 97e8e9e): nothing is flagged new
  or changed, whatever the viewer has seen.
  """
  def mark(m, _seen) do
    off = &Map.put(&1, :new, false)
    nochg = &Map.put(&1, :chg, false)

    %{
      m
      | changed: MapSet.new(),
        seen_rev: nil,
        n_changed: 0,
        feed: Enum.map(m.feed, off),
        pinned: Enum.map(m.pinned, off),
        decisions: Enum.map(m.decisions, nochg),
        claims: Enum.map(m.claims, nochg),
        key: Enum.map(m.key, nochg),
        n_new: 0
    }
  end

  @doc "Is block (map with \"id\") new to this viewer?"
  def chg?(m, b) when is_map(b), do: MapSet.member?(m.changed, b["id"] || b[:id])
  def chg?(_, _), do: false

  @doc "Ids of blocks of `kinds` changed for this viewer."
  def any_chg?(m, kinds), do: Enum.any?(m.blocks, &(&1["kind"] in kinds and MapSet.member?(m.changed, &1["id"])))

  # ---- pieces

  defp block_of(%{"kind" => nil} = b), do: block_of(Map.delete(b, "kind"))

  defp block_of(b) when not is_map_key(b, "kind") do
    md =
      [b["title"] && "**#{b["title"]}**", b["text"] || b["md"]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")

    %{"id" => b["block_id"] || b["id"], "kind" => "text", "rev" => b["rev"], "md" => md}
  end

  defp block_of(b) do
    body = if is_map(b["body"]), do: b["body"], else: %{}
    Map.merge(%{"id" => b["block_id"], "kind" => b["kind"], "rev" => b["rev"]}, body)
  end

  @doc """
  Last chat messages: [%{you, note, text, ts}]. User rows go through the session page's
  `Notes.user_split`, so harness notices (background tasks, presence refreshes, [polianka] lines)
  become muted `note` lines and only Lili's own text stays a "you" bubble.
  """
  def chat(raw) do
    for e <- Util.get(raw, :chat) || [],
        body = if(is_map(e["body"]), do: e["body"], else: %{}),
        text = to_string(body["text"] || e["text"] || ""),
        String.trim(text) != "",
        m <- chat_rows(e["kind"] == "user", text, body, e["entry_id"] || e["id"], e["ts"] || body["ts"]) do
      m
    end
  end

  defp chat_rows(false, text, _body, _id, ts), do: [%{you: false, note: false, text: text, ts: ts}]

  defp chat_rows(true, text, body, id, ts) do
    {notes, rest} = PoliankaWeb.SessionLive.Notes.user_split(text, body, id)
    ns = for n <- notes, s = Util.one(n[:summary] || n[:label]), do: %{you: false, note: true, text: s, ts: ts}
    if String.trim(rest) == "", do: ns, else: ns ++ [%{you: true, note: false, text: rest, ts: ts}]
  end

  @doc "Nav position: this report among the topic's sessions that have one, sidebar order."
  def nav(raw, nid) do
    ss = Util.get(raw, :sessions) || []
    mgr = Enum.find_value(ss, &(&1["is_root"] in [1, true] && &1["id"]))

    order =
      try do
        %{id: Util.get(raw, :topic)}
        |> PoliankaWeb.Sidebar.model_topic(mgr, ss)
        |> Map.get(:kids, [])
        |> PoliankaWeb.Sidebar.flatten()
        |> Enum.map(& &1.id)
      rescue
        _ -> ss |> Enum.sort_by(&(&1["created_at"] || "")) |> Enum.map(& &1["id"])
      end

    have = MapSet.new(Util.get(raw, :reports) || [])
    seq = Enum.filter(order, &(MapSet.member?(have, &1) or &1 == nid)) |> Enum.reject(&(&1 == mgr))
    seq = if seq == [], do: [nid], else: seq
    i = Enum.find_index(seq, &(&1 == nid)) || 0
    %{i: i + 1, n: length(seq), prev: if(i > 0, do: Enum.at(seq, i - 1)), next: Enum.at(seq, i + 1)}
  end

  defdelegate result_at(a1, a2), to: PoliankaWeb.ReportLive.Model.Revs
  defdelegate et(a1), to: PoliankaWeb.ReportLive.Model.Revs
  defdelegate rev_model(a1, a2), to: PoliankaWeb.ReportLive.Model.Revs
  defdelegate fallback_answer(a1, a2), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate plain_title(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate claim_of(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate infer_chains(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate bare(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate fig_kind(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate metrics(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate thumb(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate chat_items(a1, a2, a3, a4 \\ []), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate classify(a1, a2), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate evidence?(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate update_post?(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate update_row(a1), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate answer_ids(a1, a2), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate answer_text(a1, a2), to: PoliankaWeb.ReportLive.Model.Feed
  defdelegate attach_checks(a1, a2), to: PoliankaWeb.ReportLive.Model.Dev
  defdelegate led_to(a1, a2), to: PoliankaWeb.ReportLive.Model.Dev
  defdelegate one(a1), to: PoliankaWeb.ReportLive.Model.Util
  defdelegate footer(a1), to: PoliankaWeb.ReportLive.Model.Footer
  defdelegate links(a1), to: PoliankaWeb.ReportLive.Model.Footer
  defdelegate done_when(a1, a2), to: PoliankaWeb.ReportLive.Model.Dev
  defdelegate access_now(a1, a2), to: PoliankaWeb.ReportLive.Model.Dev
  defdelegate dev_note(a1), to: PoliankaWeb.ReportLive.Model.Dev
  defdelegate task_line(a1), to: PoliankaWeb.ReportLive.Model.Dev
end
