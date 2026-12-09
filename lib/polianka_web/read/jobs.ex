defmodule PoliankaWeb.Read.Jobs do
  @moduledoc """
  The ongoing-jobs model (port of the TS hub's web/jobs.py `badge`, views.py `_watch_by_owner` / `delegates` and
  subagents.py `rows_by_node` / `live_counts` / `roster`).

  A session's jobs are its watches (owner = session) plus its `subagents` rows: rlm sub-agents and jcode swarm
  workers (`kind: "agent"`, ids `swarm:<sid>`) and bg tasks (`kind: "task"`, ids `bg:<id>`). The sidebar / home
  marker is ONE quiet ⧗ while anything of the session runs; its tooltip lists what runs. A sub-agent row counts while
  its status is running or idle (a worker waiting on its helpers), it is not deleted, its topic is online and its
  session has not ended. A watch counts while armed.

  Pure functions take the projection rows (string-keyed, as `PoliankaWeb.Read` returns them); `load/1` and
  `pop/1` read them through `PoliankaWeb.HomeLive.Pages` (bounded, never raises).
  """
  alias PoliankaWeb.HomeLive.Pages
  import PoliankaWeb.Components.Data, only: [g: 2]

  @live ~w(running idle)
  @ended ~w(complete stopped)
  @alert_kinds ~w(failed stalled idle error)
  @tip_lines 8
  # finished command rows (hub_run_approved requests) kept per node for the recent list
  @recent_runs 10
  @fold_at 12
  @day 86_400

  defp s(nil), do: ""
  defp s(v), do: to_string(v)
  defp truthy?(v), do: v not in [nil, false, 0, "", "0"]

  def now_s, do: System.os_time(:second)

  defp unix(nil), do: nil
  defp unix(""), do: nil

  defp unix(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} ->
        DateTime.to_unix(dt)

      _ ->
        case NaiveDateTime.from_iso8601(ts) do
          {:ok, n} -> n |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()
          _ -> nil
        end
    end
  end

  defp unix(_), do: nil

  # ------------------------------------------------------------------ watches

  @doc "Decorate a watches row: badge, badge_word, alert, live, recent (TS watch_rows + _watch_by_owner)."
  def watch(w, keep_ended_s \\ @day, now \\ now_s()) do
    state = s(g(w, :state))
    kind = s(g(w, :last_kind))
    alert = kind in @alert_kinds and state == "armed"

    badge = watch_badge(state, kind, alert)
    word = watch_word(badge)

    ended = unix(g(w, :ended_at)) || unix(g(w, :updated_at)) || 0
    live = state == "armed"
    alert = alert or state == "failed"

    Map.merge(w, %{
      "badge" => badge,
      "badge_word" => word,
      "alert" => alert,
      "live" => live,
      "recent" => live or alert or now - ended < keep_ended_s
    })
  end

  @badges %{
    "armed" => "RUNNING",
    "done" => "DONE",
    "failed" => "FAILED",
    "expired" => "EXPIRED",
    "removed" => "REMOVED"
  }
  @words %{
    "RUNNING" => "running",
    "DONE" => "done",
    "FAILED" => "failed",
    "EXPIRED" => "expired",
    "REMOVED" => "removed"
  }

  defp watch_badge(_state, kind, true), do: String.upcase(kind)
  defp watch_badge(state, _kind, false), do: Map.get(@badges, state, state)

  defp watch_word(badge), do: Map.get(@words, badge, badge |> String.downcase() |> String.replace("_", " "))

  @doc "Decorated watches sorted like the TS hub: alerting, then armed, then the rest; by eta, then name."
  def watches(ws, keep_ended_s \\ @day, now \\ now_s()) do
    ws
    |> Enum.map(&watch(&1, keep_ended_s, now))
    |> Enum.sort_by(
      &{cond do
         &1["alert"] -> 0
         &1["live"] -> 1
         true -> 2
       end, s(g(&1, :eta)) |> then(fn e -> if e == "", do: "~", else: e end), s(g(&1, :name))}
    )
  end

  @doc "owner -> decorated watches."
  def watches_by_owner(ws, keep_ended_s \\ @day, now \\ now_s()),
    do: ws |> watches(keep_ended_s, now) |> Enum.group_by(&s(g(&1, :owner)))

  # ------------------------------------------------------------------ sub-agents, swarm workers, bg tasks

  @doc "Decorate a subagents row (TS subagents._decorate): live, stale, elapsed_s, task_line, dot."
  def sub(r, online, now \\ now_s()) do
    st = s(g(r, :status))

    # pi sub-agent rows are never reconciled by the host (bg:/swarm: rows are): one silent for a day is a
    # leftover of a restarted session, not a running job.
    lost =
      st in @live and not String.starts_with?(s(g(r, :id)), ["bg:", "swarm:", "run:"]) and
        case unix(g(r, :last_activity_at)) || unix(g(r, :started_at)) do
          nil -> false
          t -> now - t > @day
        end

    live = st in @live and online and not lost and not truthy?(g(r, :deleted))
    stale = st in @live and (not online or lost)

    elapsed =
      case unix(g(r, :started_at)) do
        nil ->
          nil

        start ->
          stop =
            if live, do: now, else: unix(g(r, :ended_at)) || unix(g(r, :last_activity_at)) || now

          max(0, stop - start)
      end

    first = g(r, :task) |> s() |> String.trim() |> String.split("\n", parts: 2) |> hd()
    line = if String.length(first) <= 160, do: first, else: String.slice(first, 0, 159) <> "…"

    Map.merge(r, %{
      "kind" => g(r, :kind) || "agent",
      "live" => live,
      "stale" => stale,
      "elapsed_s" => elapsed,
      "task_line" => line,
      "dot" => if(stale, do: "stale", else: st)
    })
  end

  @doc """
  node -> decorated sub-agent / bg-task rows of one topic (TS rows_by_node). `online` = the topic's online flag;
  `sessions` = the topic's session rows (an ended session runs nothing).
  """
  def subs_by_node(subs, sessions, online, now \\ now_s()) do
    ended = for x <- sessions, s(g(x, :status)) in @ended, into: MapSet.new(), do: s(g(x, :id))

    subs
    |> Enum.reject(&truthy?(g(&1, :deleted)))
    |> Enum.group_by(&s(g(&1, :node)))
    |> Map.new(fn {node, rs} ->
      on = online and not MapSet.member?(ended, node)
      {node, rs |> keep_recent_runs() |> Enum.map(&(sub(&1, on, now) |> named()))}
    end)
  end

  # command rows: live ones always stay, finished ones only the newest @recent_runs per node
  defp keep_recent_runs(rs) do
    {runs, rest} = Enum.split_with(rs, &(g(&1, :kind) == "run"))
    {finished, live} = Enum.split_with(runs, &(s(g(&1, :status)) == "done"))

    recent =
      finished
      |> Enum.sort_by(&run_end/1, :desc)
      |> Enum.take(@recent_runs)

    rest ++ live ++ recent
  end

  defp run_end(r), do: s(g(r, :ended_at) || g(r, :at))

  @doc """
  THE live count of one session's decorated sub rows (TS live_counts). `tasks` counts the live bg tasks and the
  live lands (`kind` "land": a land queued or running in a worktree); `lands` is the lands alone.
  """
  def live_counts(rows) do
    agents = Enum.filter(rows, &(&1["kind"] == "agent" and &1["live"]))
    tasks = Enum.filter(rows, &(&1["kind"] in ["task", "land", "run"] and &1["live"]))

    waiting = Enum.count(agents, &(s(g(&1, :status)) == "idle"))

    # an idle worker (jcode swarm "ready", waiting for a message) is alive but not running: not counted (Lili, 17:48)
    %{
      agents: length(agents),
      waiting: waiting,
      tasks: length(tasks),
      lands: Enum.count(tasks, &(&1["kind"] == "land")),
      total: length(agents) - waiting + length(tasks)
    }
  end

  # ------------------------------------------------------------------ the badge

  defp plural(n, one, many), do: "#{n} #{if n == 1, do: one, else: many}"

  @doc """
  The marker of one session (TS jobs.badge): `nil` when nothing runs, else
  `%{n: count, text: "⧗", tip: multi-line tooltip, head: "1 watch, 2 sub-agents running"}`.
  `watches` and `subs` are decorated rows (`watch/1`, `sub/2`).
  """
  def badge(watches, subs) do
    w = Enum.filter(watches, & &1["live"])
    n = length(w) + live_counts(subs).total

    if n == 0, do: nil, else: badge_of(n, w, subs)
  end

  defp badge_of(n, w, subs) do
    a = live_kind(subs, "agent")
    t = live_kind(subs, "task")
    ld = live_kind(subs, "land")
    rn = live_kind(subs, "run")
    head = badge_head(w, a, t, ld, rn)
    lines = badge_lines(head, w, a ++ t ++ ld ++ rn)
    %{n: n, text: "⧗", tip: Enum.join(lines, "\n"), head: head}
  end

  defp live_kind(subs, kind), do: Enum.filter(subs, &(&1["kind"] == kind and &1["live"]))

  # "1 watch, 2 sub-agents running, 1 land running, 1 command running, 1 sub-agent idle"
  defp badge_head(w, a, t, ld, rn) do
    {ar, ai} = Enum.split_with(a, &(g(&1, :status) == "running"))

    run =
      [
        {w, "watch", "watches"},
        {ar, "sub-agent", "sub-agents"},
        {t, "bg task", "bg tasks"},
        {ld, "land", "lands"},
        {rn, "command", "commands"}
      ]
      |> Enum.reject(fn {l, _, _} -> l == [] end)
      |> Enum.map_join(", ", fn {l, one, many} -> plural(length(l), one, many) end)

    # idle workers (waiting for a message) are live but not running: say so
    [
      run != "" && run <> " running",
      ai != [] && plural(length(ai), "sub-agent", "sub-agents") <> " idle"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
  end

  defp badge_lines(head, w, live_subs) do
    lines =
      [head] ++
        Enum.map(w, &"⧗ #{g(&1, :name)} — #{&1["badge_word"]}#{pct(&1)}") ++
        Enum.map(live_subs, &"⧗ #{job_name(&1, g(&1, :id))} — #{row_status(&1)}")

    if length(lines) > @tip_lines + 1,
      do: Enum.take(lines, @tip_lines + 1) ++ ["… +#{length(lines) - @tip_lines - 1} more"],
      else: lines
  end

  # a land row shows its stage (queued, lint, tests, merge), a command row its state, where a sub-agent shows its status
  defp row_status(r) do
    stage = s(g(r, :last_line))
    if r["kind"] in ["land", "run"] and stage != "", do: stage, else: s(g(r, :status))
  end

  defp pct(w) do
    case g(w, :pct) do
      p when is_number(p) -> if w["live"], do: " #{round(p)}%", else: ""
      _ -> ""
    end
  end

  # ------------------------------------------------------------------ per topic

  @doc """
  Pure: node -> badge (only nodes with something running) of one topic, from `Read.topic/1`'s map (or its
  `sessions` list + `online`), `Read.watches/1` rows and the topic's `subagents` rows.
  """
  def badges(sessions, online, watches, subs, now \\ now_s()) do
    by_owner = watches_by_owner(watches, @day, now)
    by_node = subs_by_node(subs, sessions, online, now)

    (Map.keys(by_owner) ++ Map.keys(by_node))
    |> Enum.uniq()
    |> Enum.flat_map(fn nid ->
      case badge(Map.get(by_owner, nid, []), Map.get(by_node, nid, [])) do
        nil -> []
        b -> [{nid, b}]
      end
    end)
    |> Map.new()
  end

  @doc "Topic online flag from a topic row (missing = online, like the session header)."
  def online?(topic_row), do: g(topic_row || %{}, :online) not in [0, false]

  @doc "Read a topic's subagents rows (bounded; [] on error)."
  def subagents(tid) do
    case Pages.read(:table, [tid, "subagents"]) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  @doc "Impure: node -> badge for topic `tid` (reads topic, watches, subagents)."
  def load(tid) do
    with {:ok, %{} = m} <- Pages.read(:topic, [tid, [slim: true]]) do
      ws =
        case Pages.read(:watches, [tid]) do
          {:ok, l} when is_list(l) -> l
          _ -> []
        end

      badges(m[:sessions] || [], online?(m[:topic]), ws, live_subagents(tid))
    else
      _ -> %{}
    end
  end

  # ------------------------------------------------------------------ roster (popover / session page)

  @doc "Depth-first, a parent before its children, siblings by start then id; adds `level` (TS _order)."
  def order(rows) do
    ids = MapSet.new(rows, &s(g(&1, :id)))

    kids =
      Enum.group_by(rows, fn r ->
        p = s(g(r, :parent))
        if p != "" and MapSet.member?(ids, p), do: p, else: nil
      end)
      |> Map.new(fn {k, v} ->
        {k, Enum.sort_by(v, &{s(g(&1, :started_at) || g(&1, :first_seen)), s(g(&1, :id))})}
      end)

    walk(kids, nil, 0, MapSet.new())
  end

  defp walk(kids, par, level, seen) do
    Enum.flat_map(Map.get(kids, par, []), fn r ->
      id = s(g(r, :id))

      if MapSet.member?(seen, id),
        do: [],
        else: [Map.put(r, "level", level) | walk(kids, id, level + 1, MapSet.put(seen, id))]
    end)
  end

  @doc "The roster of one session's decorated rows (TS roster): rows shown, folded older finished rows, counts."
  def roster(rows, fold_at \\ @fold_at) do
    rows = order(rows)
    by_id = Map.new(rows, &{s(g(&1, :id)), &1})
    lc = live_counts(rows)

    {shown, folded} =
      if length(rows) > fold_at do
        keep = rows |> Enum.filter(& &1["live"]) |> MapSet.new(&s(g(&1, :id))) |> ancestors(by_id)

        keep =
          rows
          |> Enum.reject(&MapSet.member?(keep, s(g(&1, :id))))
          |> Enum.sort_by(&s(g(&1, :last_activity_at) || g(&1, :started_at)), :desc)
          |> Enum.reduce_while(keep, fn r, k ->
            if MapSet.size(k) >= fold_at,
              do: {:halt, k},
              else: {:cont, MapSet.put(k, s(g(r, :id)))}
          end)
          |> ancestors(by_id)

        Enum.split_with(rows, &MapSet.member?(keep, s(g(&1, :id))))
      else
        {rows, []}
      end

    %{
      rows: shown,
      folded: folded,
      total: length(rows),
      n_running: lc.total,
      n_agents_running: lc.agents,
      n_waiting: lc.waiting,
      n_tasks_running: lc.tasks
    }
  end

  defp ancestors(keep, by_id) do
    Enum.reduce(keep, keep, fn id, acc -> up(s(g(by_id[id], :parent)), by_id, acc) end)
  end

  defp up(p, by_id, acc) do
    if Map.has_key?(by_id, p) and not MapSet.member?(acc, p),
      do: up(s(g(by_id[p], :parent)), by_id, MapSet.put(acc, p)),
      else: acc
  end

  @doc """
  The jobs of one session for the popover and the session page (TS frag_jobs + delegates):
  `%{session, online, watches (recent, 3 days), older_jobs, subs (roster rows + folded), roster, badge}`.
  Pure over the rows of its topic.
  """
  def session_jobs(nid, sessions, online, watches, subs, now \\ now_s()) do
    nid = s(nid)
    sess = Enum.find(sessions, &(s(g(&1, :id)) == nid)) || %{"id" => nid}
    ws = watches |> watches_by_owner(3 * @day, now) |> Map.get(nid, [])
    rows = subs_by_node(subs, sessions, online, now) |> Map.get(nid, [])
    ro = roster(rows)
    recent = Enum.filter(ws, & &1["recent"])

    %{
      session: sess,
      online: online,
      watches: recent,
      older_jobs: length(ws) - length(recent),
      subs: ro.rows ++ ro.folded,
      roster: ro,
      badge: badge(ws, rows)
    }
  end

  @doc "Impure: `session_jobs/6` for node `nid` (resolves its topic)."
  def pop(nid) do
    with {:ok, node} <- Pages.read(:node, [nid]),
         tid when is_binary(tid) <- g(node, :topic),
         {:ok, %{} = m} <- Pages.read(:topic, [tid, [slim: true]]) do
      ws =
        case Pages.read(:watches, [tid]) do
          {:ok, l} when is_list(l) -> l
          _ -> []
        end

      {:ok, session_jobs(nid, m[:sessions] || [node], online?(m[:topic]), ws, subagents(tid))}
    else
      {:error, _} = e -> e
      _ -> {:error, :not_found}
    end
  end

  # ------------------------------------------------------------------ the calm list (jobs dialog design A)

  @quiet_s 600

  @doc """
  One job of a session, normalised for the calm list and the job sheet, from a decorated watch (`watch/3`) or sub
  row (`sub/3`): `jid` (`watch:<id>`, `bg:<id>`, `swarm:<sid>` or the sub id), `kind` ("bg" | "watch" | "worker" |
  "agent"), `name`, `live`, `last_line`, `pct`, `eta`, `elapsed_s`, `quiet` (running but no output for 10 min),
  `dot`, `started_at`, `last_out_at`, `command`, `log_path`, `row` (the source row).
  """
  def job(row, now \\ now_s())

  def job(%{"badge" => _} = w, now), do: watch_job(w, now)
  def job(r, now), do: sub_job(r, now)

  defp watch_job(w, now) do
    spec = g(w, :spec) || %{}
    live = w["live"] == true
    kind = s(g(w, :last_kind))
    last_out = g(w, :last_check_at) || g(w, :updated_at)

    %{
      "jid" => "watch:" <> s(g(w, :id)),
      "kind" => "watch",
      "name" => s(g(w, :name)),
      "live" => live,
      "last_line" => last_line(g(w, :last_digest)) || s(g(w, :title)),
      "pct" => num(g(w, :pct)),
      "eta" => g(w, :eta),
      "elapsed_s" =>
        elapsed(
          g(w, :created_at),
          if(live, do: nil, else: g(w, :ended_at) || g(w, :updated_at)),
          now
        ),
      "quiet" => live and kind in ~w(stalled idle),
      "alert" => w["alert"] == true,
      "dot" =>
        cond do
          w["alert"] -> "failed"
          live -> "running"
          true -> s(g(w, :state))
        end,
      "status" => w["badge_word"],
      "started_at" => g(w, :created_at),
      "last_out_at" => last_out,
      "command" => g(spec, :check) || g(spec, :cmd),
      "log_path" => watch_log(spec),
      "wakes" => g(spec, :wake),
      "owner" => s(g(w, :owner)),
      "row" => w
    }
  end

  defp sub_job(r, now) do
    id = s(g(r, :id))
    kind = sub_kind(r, id)
    live = r["live"] == true
    last_out = g(r, :last_activity_at) || g(r, :started_at)

    quiet_for =
      case unix(last_out) do
        nil -> 0
        t -> now - t
      end

    line = Enum.find([g(r, :last_line), g(r, :activity), r["task_line"]], &(s(&1) |> String.trim() != ""))

    %{
      "jid" => id,
      "kind" => kind,
      "name" => job_name(r, id),
      "live" => live,
      "last_line" => last_line(line),
      "pct" => nil,
      "eta" => nil,
      "elapsed_s" => r["elapsed_s"],
      # an idle worker waits for a message: silence is expected, not a warning
      "quiet" => live and s(g(r, :status)) != "idle" and quiet_for > @quiet_s,
      "alert" => r["dot"] == "failed",
      "dot" => r["dot"],
      "status" => s(g(r, :status)),
      "started_at" => g(r, :started_at),
      "last_out_at" => last_out,
      "command" => g(r, :command) || r["task_line"],
      "log_path" => g(r, :log_path),
      "wakes" => nil,
      "owner" => s(g(r, :node)),
      "row" => r
    }
  end

  defp sub_kind(%{"kind" => "task"}, _id), do: "bg"
  defp sub_kind(%{"kind" => "land"}, _id), do: "land"
  defp sub_kind(%{"kind" => "run"}, _id), do: "run"
  defp sub_kind(_r, id), do: if(String.starts_with?(id, "swarm:"), do: "worker", else: "agent")

  defp num(p) when is_number(p), do: p
  defp num(_), do: nil

  defp watch_log(spec) do
    Enum.find_value(
      [
        g(g(spec, :stalled_when), :log_path),
        g(g(spec, :progress), :log_path),
        g(spec, :log_path)
      ],
      &(is_binary(&1) and &1 != "" and &1)
    )
  end

  defp elapsed(start, stop, now) do
    case unix(start) do
      nil -> nil
      t0 -> max(0, (unix(stop) || now) - t0)
    end
  end

  @doc "The last non-blank line of a text (nil when blank), at most 200 chars."
  def last_line(nil), do: nil

  def last_line(t) do
    t
    |> to_string()
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> List.last()
    |> case do
      nil -> nil
      l -> if String.length(l) <= 200, do: l, else: String.slice(l, 0, 199) <> "…"
    end
  end

  @doc """
  The calm list of a session (`session_jobs/6` output): running jobs only (alerting and quiet first, then oldest
  first), removed watches hidden, a watch registered twice under one name shown once; finished jobs only counted.
  Live workers waiting for a message (idle) are kept apart from the running ones.
  `%{running, idle, finished, n_finished_jobs, n_watches_done}`.
  """
  def calm(%{watches: ws, subs: subs}, now \\ now_s()) do
    ws = ws |> Enum.reject(&(s(g(&1, :state)) == "removed")) |> dedupe()
    jobs = Enum.map(ws, &job(&1, now)) ++ Enum.map(subs, &job(&1, now))
    {run, fin} = Enum.split_with(jobs, & &1["live"])
    {idle, run} = Enum.split_with(run, &idle?/1)
    day = now - @day

    fin =
      fin
      |> Enum.filter(&((unix(g(&1["row"], :ended_at)) || unix(&1["last_out_at"]) || now) >= day))
      |> Enum.sort_by(&s(g(&1["row"], :ended_at) || &1["last_out_at"]), :desc)

    run =
      Enum.sort_by(
        run,
        &{if(&1["alert"] or &1["quiet"], do: 0, else: 1), s(&1["started_at"]), &1["name"]}
      )

    %{
      running: run,
      idle: Enum.sort_by(idle, &{s(&1["started_at"]), &1["name"]}),
      finished: fin,
      n_watches_done: Enum.count(fin, &(&1["kind"] == "watch")),
      n_finished_jobs: Enum.count(fin, &(&1["kind"] != "watch"))
    }
  end

  # a live worker / sub-agent waiting for a message (jcode swarm "ready") is not running
  defp idle?(j), do: j["kind"] in ~w(worker agent) and j["status"] == "idle"

  # one watch per (name): the armed one, else the newest
  defp dedupe(ws) do
    ws
    |> Enum.group_by(&s(g(&1, :name)))
    |> Enum.map(fn {_, l} ->
      Enum.max_by(
        l,
        &{if(&1["live"], do: 1, else: 0), s(g(&1, :updated_at) || g(&1, :created_at))}
      )
    end)
  end

  @doc "Find one job (`jid`) in a session's `session_jobs/6` output, including folded / older ones (nil if absent)."
  def find_job(%{watches: ws, subs: subs}, jid, now \\ now_s()) do
    case jid do
      "watch:" <> wid -> Enum.find(ws, &(s(g(&1, :id)) == wid))
      _ -> Enum.find(subs, &(s(g(&1, :id)) == jid))
    end
    |> case do
      nil -> nil
      row -> job(row, now)
    end
  end

  @doc "\"ETA 14h\" from a watch eta: seconds left, an ISO time or free text."
  def fmt_eta(nil, _now), do: nil
  def fmt_eta("", _now), do: nil
  def fmt_eta(sec, _now) when is_number(sec), do: "ETA " <> fmt_dur(round(sec))

  def fmt_eta(e, now) when is_binary(e) do
    case unix(e) do
      nil -> "ETA " <> e
      t -> "ETA " <> fmt_dur(max(0, t - now))
    end
  end

  def fmt_eta(_, _), do: nil

  @doc "A short duration: 45s, 12m, 3h 05m, 2d 4h."
  def fmt_dur(sec) when sec < 60, do: "#{sec}s"
  def fmt_dur(sec) when sec < 3600, do: "#{div(sec, 60)}m"

  def fmt_dur(sec) when sec < @day,
    do: "#{div(sec, 3600)}h #{String.pad_leading("#{div(rem(sec, 3600), 60)}", 2, "0")}m"

  def fmt_dur(sec), do: "#{div(sec, @day)}d #{div(rem(sec, @day), 3600)}h"

  @doc "Seconds since an ISO time (nil when unknown)."
  def since(ts, now \\ now_s()) do
    case unix(ts) do
      nil -> nil
      t -> max(0, now - t)
    end
  end

  @doc """
  A check time for people: epoch ms / s or ISO → "in 4m" / "3m ago" / "now", with the clock time (UTC) for the title.
  """
  def fmt_when(nil, _now), do: nil
  def fmt_when("", _now), do: nil

  def fmt_when(v, now) do
    case epoch_s(v) do
      nil ->
        to_string(v)

      t ->
        d = t - now

        cond do
          abs(d) < 30 -> "now"
          d > 0 -> "in " <> fmt_dur(d)
          true -> fmt_dur(-d) <> " ago"
        end
    end
  end

  defp epoch_s(v) when is_integer(v) and v > 100_000_000_000, do: div(v, 1000)
  defp epoch_s(v) when is_integer(v), do: v
  defp epoch_s(v) when is_float(v) and v > 100_000_000_000, do: round(v / 1000)
  defp epoch_s(v) when is_float(v), do: round(v)

  defp epoch_s(v) when is_binary(v) do
    unix(v) ||
      case Integer.parse(v) do
        {i, ""} -> if i > 100_000_000_000, do: div(i, 1000), else: i
        _ -> nil
      end
  end

  defp epoch_s(_), do: nil

  @doc """
  Display name of a job row. jcode swarm workers (`swarm:session_<name>_<ms>_<hex>`) show their
  swarm name first, then the lane label: "rose · pi-sandbox".
  """
  def job_name(r, id) do
    label = s(g(r, :name))

    case swarm_name(s(id)) || swarm_name(s(g(r, :id))) do
      nil ->
        if label == "", do: s(id), else: label

      n ->
        if label in ["", n] or String.starts_with?(label, "session_"),
          do: n,
          else: n <> " · " <> label
    end
  end

  defp named(r) do
    id = s(g(r, :id))
    if String.starts_with?(id, "swarm:"), do: Map.put(r, "name", job_name(r, id)), else: r
  end

  @doc "Swarm name from a jcode session id or a `swarm:` job id, else nil."
  def swarm_name(id) when is_binary(id) do
    case Regex.run(~r/^(?:swarm:)?session_([a-z][a-z0-9-]*)_\d{6,}_[0-9a-f]+$/, id) do
      [_, n] -> n
      _ -> nil
    end
  end

  def swarm_name(_), do: nil

  @doc """
  The subagents rows that can be live (status running or idle): all the badge counts, so the sidebar and the page
  header ship these rows alone instead of the whole table (17k rows on the manager topic). An old node ignores
  `where:` and ships the whole table: same badge.
  """
  def live_subagents(tid) do
    case Pages.read(:table, [tid, "subagents", [where: [{"status", @live}]]]) do
      {:ok, l} when is_list(l) -> l
      {:error, why} when is_binary(why) or why == :unavailable -> subagents(tid)
      _ -> []
    end
  end
end
