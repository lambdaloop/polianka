defmodule Polianka.Jobs.Core do
  @moduledoc """
  Pure job table from ext/host/jcode-map.ts (JcodeJobs): jcode background tasks (`bg`) and swarm members (`swarm`)
  folded into rows keyed by id. No clock and no IO: `now` is ms and every source is passed in.

  A row: `%{"id", "kind" ("bg" | "swarm"), "owner", "name", "status" ("running" | "idle" | "done" | "failed" |
  "cancelled"; idle = a swarm member alive but not in a turn), "reason", "started_at", "ended_at", "last_line", "summary", "model", "parent", "pid", "exit_code"}`.
  """

  @cap 200
  @young_ms 60_000
  @stale_finished_ms 10 * 60_000
  @id_re ~r/^[A-Za-z0-9_-]{1,64}$/

  def terminal?(s), do: s in ["done", "failed", "cancelled"]

  @doc """
  jcode swarm status -> row status (jcode-map.ts SWARM_DONE): terminal ones end the row, `running` (and a missing
  status) is running, every other live status (`ready`, `spawned`, `queued`, ...) is a member that is alive but not
  in a turn: "idle", never "running".
  """
  def swarm_status(s) do
    case s && String.downcase(to_string(s)) do
      x when x in ["completed", "done"] -> "done"
      x when x in ["failed", "error", "crashed"] -> "failed"
      x when x in ["stopped", "cancelled", "killed"] -> "cancelled"
      x when x in [nil, "", "running", "running_stale", "streaming", "thinking"] -> "running"
      _ -> "idle"
    end
  end

  defp live?(status), do: status in ["running", "idle"]

  def new, do: %{rows: %{}, seen_files: MapSet.new(), first_seen: %{}}

  @doc "put: merge a row. A terminal row is not revived unless `revive: true`; started_at is kept; capped at 200."
  def put(st, row, now, opts \\ []) do
    id = row["id"]
    old = st.rows[id]

    cond do
      old && terminal?(old["status"]) && not terminal?(row["status"] || old["status"]) &&
          not Keyword.get(opts, :revive, false) ->
        st

      true ->
        merged = Map.merge(old || %{"started_at" => now, "status" => "running"}, drop_nils(row))
        merged = if old && old["started_at"], do: Map.put(merged, "started_at", old["started_at"]), else: merged

        merged =
          if terminal?(merged["status"]) and merged["ended_at"] == nil,
            do: Map.put(merged, "ended_at", now),
            else: merged

        st = %{st | rows: Map.put(st.rows, id, merged), first_seen: Map.put_new(st.first_seen, id, now)}
        cap(st)
    end
  end

  defp drop_nils(m), do: m |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()

  defp cap(st) do
    if map_size(st.rows) <= @cap do
      st
    else
      drop =
        st.rows
        |> Map.values()
        |> Enum.filter(&terminal?(&1["status"]))
        |> Enum.sort_by(&(&1["ended_at"] || 0))
        |> Enum.take(map_size(st.rows) - @cap)
        |> Enum.map(& &1["id"])

      %{st | rows: Map.drop(st.rows, drop), first_seen: Map.drop(st.first_seen, drop)}
    end
  end

  defp retire(st, ids, reason, now) do
    Enum.reduce(ids, st, fn id, st ->
      put(st, %{"id" => id, "status" => "cancelled", "reason" => reason}, now)
    end)
  end

  @doc "A background_progress event: `%{task_id, label, summary, done}`."
  def on_progress(st, f, now) do
    id = f["task_id"]

    if is_binary(id) do
      put(
        st,
        %{
          "id" => id,
          "kind" => "bg",
          "name" => f["label"],
          "summary" => f["summary"],
          "status" => if(f["done"], do: "done")
        },
        now
      )
    else
      st
    end
  end

  @doc """
  Swarm members of `owner` (`sessions`: maps with session_id, parent_session_id, swarm_status, agent_label, title,
  model). `loaded`: set of jcode-loaded session ids or nil when unknown. Members no longer listed retire.
  """
  def on_sessions(st, owner, sessions, loaded, now) do
    st =
      Enum.reduce(sessions, st, fn s, st ->
        id = s["session_id"]
        status = swarm_status(s["swarm_status"])

        dead = live?(status) and loaded != nil and not MapSet.member?(loaded, id)
        {status, reason} = if dead, do: {"cancelled", "no longer loaded by jcode"}, else: {status, nil}
        revive = loaded != nil and MapSet.member?(loaded, id)

        # jcode-map.ts onSessions: a dead member never seen before is old history, not a job row
        if dead and st.rows[id] == nil,
          do: st,
          else:
            put(
              st,
              %{
                "id" => id,
                "kind" => "swarm",
                "owner" => owner,
                "parent" => s["parent_session_id"],
                "name" => s["agent_label"] || s["title"],
                "model" => s["model"],
                "status" => status,
                "reason" => reason
              },
              now,
              revive: revive
            )
      end)

    listed = MapSet.new(sessions, & &1["session_id"])

    gone =
      for {id, r} <- st.rows,
          r["kind"] == "swarm",
          r["owner"] == owner,
          live?(r["status"]),
          not MapSet.member?(listed, id),
          do: id

    retire(st, gone, "no longer listed by jcode", now)
  end

  @doc """
  jcode bg status files (`*.status.json` already decoded). `pid_alive?` is `fun(pid) -> boolean`. `complete?`: the
  file list is authoritative so unseen running rows retire (after the young grace).
  """
  def on_bg_files(st, owner, files, pid_alive?, now, complete? \\ true) do
    st = Enum.reduce(files, st, &bg_file(&1, &2, owner, pid_alive?, now))

    if complete? do
      listed = MapSet.new(files, & &1["task_id"])

      gone =
        for {id, r} <- st.rows,
            r["kind"] == "bg",
            r["owner"] in [owner, nil],
            r["status"] == "running",
            not MapSet.member?(listed, id),
            MapSet.member?(st.seen_files, id) or now - Map.get(st.first_seen, id, now) >= @young_ms,
            do: id

      retire(st, gone, "no longer reported by jcode", now)
    else
      st
    end
  end

  defp bg_file(f, st, owner, pid_alive?, now) do
    id = f["task_id"]
    finished = f["status"] in ["completed", "failed", "superseded"]
    done_at = parse_ms(f["completed_at"])

    cond do
      not (is_binary(id) and Regex.match?(@id_re, id)) ->
        st

      (finished and st.rows[id] == nil and done_at) && now - done_at > @stale_finished_ms ->
        %{st | seen_files: MapSet.put(st.seen_files, id)}

      true ->
        {status, reason} = bg_status(f, pid_alive?)

        row = %{
          "id" => id,
          "kind" => "bg",
          "owner" => owner,
          "name" => f["display_name"] || f["tool_name"],
          "status" => status,
          "reason" => reason,
          "pid" => f["pid"],
          "exit_code" => f["exit_code"],
          "started_at" => parse_ms(f["started_at"]),
          "ended_at" => done_at
        }

        st = put(st, row, now)
        %{st | seen_files: MapSet.put(st.seen_files, id)}
    end
  end

  defp bg_status(f, pid_alive?) do
    case f["status"] do
      "completed" ->
        {if(f["exit_code"] in [nil, 0], do: "done", else: "failed"), f["error"]}

      "failed" ->
        {"failed", f["error"]}

      "superseded" ->
        {"cancelled", "superseded"}

      # jcode-map.ts:685
      _ ->
        lp = if(f["detached"] == true, do: f["pid"], else: f["owner_pid"] || f["pid"])
        if(lp != nil and not pid_alive?.(lp), do: {"failed", "lost: its process is gone"}, else: {"running", nil})
    end
  end

  @doc "Ids to tail: running bg rows, plus rows that ended since their last tail (one last read)."
  def tail_ids(st) do
    for {id, r} <- st.rows,
        r["kind"] == "bg",
        r["status"] == "running" or r["tailed_final"] != true,
        Regex.match?(@id_re, id),
        do: id
  end

  def set_tail(st, id, line) do
    case st.rows[id] do
      nil ->
        st

      r ->
        r = if line, do: Map.put(r, "last_line", line), else: r
        r = if terminal?(r["status"]), do: Map.put(r, "tailed_final", true), else: r
        %{st | rows: Map.put(st.rows, id, r)}
    end
  end

  def rows(st), do: st.rows |> Map.values() |> Enum.sort_by(&(&1["started_at"] || 0))

  def parse_ms(nil), do: nil
  def parse_ms(n) when is_integer(n), do: if(n < 10_000_000_000, do: n * 1000, else: n)
  def parse_ms(n) when is_float(n), do: parse_ms(trunc(n))

  def parse_ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  @task_max 2000
  @activity_max 300

  @doc "A job row as a `subagent.updated` host row (subagents.ts hostRow)."
  def host_row(node, r) do
    %{
      "id" => "#{r["kind"]}:#{r["id"]}",
      "node" => node,
      "kind" => if(r["kind"] == "swarm", do: "agent", else: "task"),
      "name" => clip(r["name"] || r["id"], 120),
      "task" => clip(r["summary"], @task_max),
      "model" => clip(r["model"], 120),
      "status" => r["status"],
      "reason" => clip(r["reason"], 200),
      "last_line" => clip(r["last_line"], @activity_max),
      "activity" => clip(r["summary"] || r["last_line"], @activity_max),
      "parent" => r["parent"],
      "depth" => 1,
      "exit_code" => r["exit_code"],
      "started_at" => r["started_at"],
      "ended_at" => r["ended_at"],
      "msgs_in" => 0,
      "msgs_out" => 0,
      "deleted" => false
    }
  end

  defp clip(nil, _), do: nil
  defp clip(s, n), do: Polianka.Watches.Core.truncate(s, n)

  @hard ~w(status reason name parent depth model exit_code task started_at ended_at)
  @soft ~w(activity last_line)

  @doc "Which host rows changed: `{changed_rows, new_fingerprints}`; soft-only changes at most every `soft_ms`."
  def diff(rows, prints, now, soft_ms \\ 10_000) do
    Enum.reduce(rows, {[], prints}, fn r, {out, p} ->
      hard = Map.take(r, @hard)
      soft = Map.take(r, @soft)

      case p[r["id"]] do
        {^hard, ^soft, _} -> {out, p}
        {^hard, _, at} when now - at < soft_ms -> {out, p}
        _ -> {[r | out], Map.put(p, r["id"], {hard, soft, now})}
      end
    end)
    |> then(fn {o, p} -> {Enum.reverse(o), p} end)
  end
end
