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

  @live ~w(running idle)
  @ended ~w(complete stopped)
  @alert_kinds ~w(failed stalled idle error)
  @tip_lines 8
  @fold_at 12
  @day 86_400

  defp g(m, k), do: Pages.g(m, k)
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

    badge =
      if alert,
        do: String.upcase(kind),
        else: Map.get(%{"armed" => "RUNNING", "done" => "DONE", "failed" => "FAILED", "expired" => "EXPIRED", "removed" => "REMOVED"}, state, state)

    word =
      Map.get(%{"RUNNING" => "running", "DONE" => "done", "FAILED" => "failed", "EXPIRED" => "expired", "REMOVED" => "removed"}, badge,
        badge |> String.downcase() |> String.replace("_", " "))

    ended = unix(g(w, :ended_at)) || unix(g(w, :updated_at)) || 0
    live = state == "armed"
    alert = alert or state == "failed"

    Map.merge(w, %{"badge" => badge, "badge_word" => word, "alert" => alert, "live" => live,
      "recent" => live or alert or now - ended < keep_ended_s})
  end

  @doc "Decorated watches sorted like the TS hub: alerting, then armed, then the rest; by eta, then name."
  def watches(ws, keep_ended_s \\ @day, now \\ now_s()) do
    ws
    |> Enum.map(&watch(&1, keep_ended_s, now))
    |> Enum.sort_by(&{cond do
        &1["alert"] -> 0
        &1["live"] -> 1
        true -> 2
      end, s(g(&1, :eta)) |> then(fn e -> if e == "", do: "~", else: e end), s(g(&1, :name))})
  end

  @doc "owner -> decorated watches."
  def watches_by_owner(ws, keep_ended_s \\ @day, now \\ now_s()),
    do: ws |> watches(keep_ended_s, now) |> Enum.group_by(&s(g(&1, :owner)))

  # ------------------------------------------------------------------ sub-agents, swarm workers, bg tasks

  @doc "Decorate a subagents row (TS subagents._decorate): live, stale, elapsed_s, task_line, dot."
  def sub(r, online, now \\ now_s()) do
    st = s(g(r, :status))
    live = st in @live and online and not truthy?(g(r, :deleted))
    stale = st in @live and not online

    elapsed =
      case unix(g(r, :started_at)) do
        nil ->
          nil

        start ->
          stop = if live, do: now, else: unix(g(r, :ended_at)) || unix(g(r, :last_activity_at)) || now
          max(0, stop - start)
      end

    first = g(r, :task) |> s() |> String.trim() |> String.split("\n", parts: 2) |> hd()
    line = if String.length(first) <= 160, do: first, else: String.slice(first, 0, 159) <> "…"

    Map.merge(r, %{"kind" => g(r, :kind) || "agent", "live" => live, "stale" => stale, "elapsed_s" => elapsed,
      "task_line" => line, "dot" => if(stale, do: "stale", else: st)})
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
      {node, Enum.map(rs, &sub(&1, on, now))}
    end)
  end

  @doc "THE live count of one session's decorated sub rows (TS live_counts)."
  def live_counts(rows) do
    agents = Enum.filter(rows, &(&1["kind"] == "agent" and &1["live"]))
    tasks = Enum.filter(rows, &(&1["kind"] == "task" and &1["live"]))
    %{agents: length(agents), waiting: Enum.count(agents, &(s(g(&1, :status)) == "idle")), tasks: length(tasks),
      total: length(agents) + length(tasks)}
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
    a = Enum.filter(subs, &(&1["kind"] == "agent" and &1["live"]))
    t = Enum.filter(subs, &(&1["kind"] == "task" and &1["live"]))
    n = length(w) + live_counts(subs).total

    if n == 0 do
      nil
    else
      head =
        [{w, "watch", "watches"}, {a, "sub-agent", "sub-agents"}, {t, "bg task", "bg tasks"}]
        |> Enum.reject(fn {l, _, _} -> l == [] end)
        |> Enum.map_join(", ", fn {l, one, many} -> plural(length(l), one, many) end)
        |> Kernel.<>(" running")

      lines =
        [head] ++
          Enum.map(w, &"⧗ #{g(&1, :name)} — #{&1["badge_word"]}#{pct(&1)}") ++
          Enum.map(a ++ t, &"⧗ #{g(&1, :name)} — #{g(&1, :status)}")

      lines =
        if length(lines) > @tip_lines + 1,
          do: Enum.take(lines, @tip_lines + 1) ++ ["… +#{length(lines) - @tip_lines - 1} more"],
          else: lines

      %{n: n, text: "⧗", tip: Enum.join(lines, "\n"), head: head}
    end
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
    with {:ok, %{} = m} <- Pages.read(:topic, [tid]) do
      ws = case Pages.read(:watches, [tid]) do
        {:ok, l} when is_list(l) -> l
        _ -> []
      end

      badges(m[:sessions] || [], online?(m[:topic]), ws, subagents(tid))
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
      |> Map.new(fn {k, v} -> {k, Enum.sort_by(v, &{s(g(&1, :started_at) || g(&1, :first_seen)), s(g(&1, :id))})} end)

    walk(kids, nil, 0, MapSet.new())
  end

  defp walk(kids, par, level, seen) do
    Enum.flat_map(Map.get(kids, par, []), fn r ->
      id = s(g(r, :id))
      if MapSet.member?(seen, id), do: [], else: [Map.put(r, "level", level) | walk(kids, id, level + 1, MapSet.put(seen, id))]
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
            if MapSet.size(k) >= fold_at, do: {:halt, k}, else: {:cont, MapSet.put(k, s(g(r, :id)))}
          end)
          |> ancestors(by_id)

        Enum.split_with(rows, &MapSet.member?(keep, s(g(&1, :id))))
      else
        {rows, []}
      end

    %{rows: shown, folded: folded, total: length(rows), n_running: lc.total, n_agents_running: lc.agents,
      n_waiting: lc.waiting, n_tasks_running: lc.tasks}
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

    %{session: sess, online: online, watches: recent, older_jobs: length(ws) - length(recent),
      subs: ro.rows ++ ro.folded, roster: ro, badge: badge(ws, rows)}
  end

  @doc "Impure: `session_jobs/6` for node `nid` (resolves its topic)."
  def pop(nid) do
    with {:ok, node} <- Pages.read(:node, [nid]),
         tid when is_binary(tid) <- g(node, :topic),
         {:ok, %{} = m} <- Pages.read(:topic, [tid]) do
      ws = case Pages.read(:watches, [tid]) do
        {:ok, l} when is_list(l) -> l
        _ -> []
      end

      {:ok, session_jobs(nid, m[:sessions] || [node], online?(m[:topic]), ws, subagents(tid))}
    else
      {:error, _} = e -> e
      _ -> {:error, :not_found}
    end
  end

  @doc "Elapsed seconds as the TS hub shows them."
  def fmt_elapsed(nil), do: ""
  def fmt_elapsed(sec) when sec < 60, do: "#{sec}s"
  def fmt_elapsed(sec) when sec < 3600, do: "#{div(sec, 60)}m #{String.pad_leading("#{rem(sec, 60)}", 2, "0")}s"
  def fmt_elapsed(sec), do: "#{div(sec, 3600)}h #{String.pad_leading("#{div(rem(sec, 3600), 60)}", 2, "0")}m"
end
