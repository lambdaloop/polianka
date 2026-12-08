defmodule PoliankaWeb.Read.Reports do
  @moduledoc """
  Report, results, ledger, watches and check reads behind `PoliankaWeb.Read`.
  """
  alias Polianka.Core.Indexes
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.{Nodes, Topics}

  require Logger

  @doc "Results of a topic, newest first, each with `\"node_name\"`. `status:` filter."
  @spec results(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.row()])
  def results(tid, opts \\ []) do
    with {:ok, l} <- Topics.topic_table(tid, "results", opts),
         {:ok, ss} <- Read.rows(tid, "sessions", Read.timeout(opts)) do
      names = Map.new(ss, &{&1["id"], &1["name"]})
      l = if s = opts[:status], do: Enum.filter(l, &(&1["status"] == s)), else: l
      l = Enum.map(l, &Map.put(&1, "node_name", names[&1["node"]]))
      {:ok, Enum.sort_by(l, &(&1["created_at"] || ""), :desc)}
    end
  end

  @doc "Ledger entries of a topic (newest first). `status:` filter (\"active\", \"proposed\", ...)."
  @spec ledger(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.row()])
  def ledger(tid, opts \\ []) do
    with {:ok, l} <- Topics.topic_table(tid, "ledger_entries", opts) do
      l = if s = opts[:status], do: Enum.filter(l, &(&1["status"] == s)), else: l
      {:ok, Enum.sort_by(l, &{&1["ts"] || "", &1["event_rowid"] || 0}, :desc)}
    end
  end

  @doc """
  Watches of a topic (newest first). A watch's status comes from the seen half of its `watch` record when there is
  one (the runner is its only writer, spec c11), else from the projection's `watches` row.
  """
  @spec watches(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.row()])
  def watches(tid, opts \\ []) do
    with {:ok, l} <- Topics.topic_table(tid, "watches", opts),
         do: {:ok, l |> seen_status(tid, Read.timeout(opts)) |> Enum.sort_by(&(&1["created_at"] || ""), :desc)}
  end

  # seen state of a watch record -> the projection's watch state; others (ok, ended, error) keep the projection's
  @seen_states %{
    "armed" => "armed",
    "done" => "done",
    "failed" => "failed",
    "expired" => "expired",
    "gone" => "removed"
  }

  @doc "Overlay the seen status of the topic's watch records on its projection `watches` rows (read only)."
  def seen_status([], _tid, _t), do: []

  def seen_status(rows, tid, t) do
    sql = "SELECT id, state, reason FROM records WHERE topic = ?1 AND kind = 'watch' AND half = 'seen'"

    case Read.q(sql, [tid], t) do
      {:ok, seen} ->
        by_id = for [id, st, why] <- seen, Map.has_key?(@seen_states, st), into: %{}, do: {id, {@seen_states[st], why}}
        Enum.map(rows, &overlay(&1, by_id[&1["id"]]))

      {:error, why} ->
        Logger.warning("watch seen status of topic #{tid}: #{inspect(why)}; showing the projection")
        rows
    end
  end

  defp overlay(row, nil), do: row
  defp overlay(row, {"armed", _}), do: Map.put(row, "state", "armed")
  defp overlay(row, {s, why}), do: Map.merge(row, %{"state" => s, "end_reason" => why || row["end_reason"]})

  @doc """
  Report of session `nid`: `%{report: reports row | nil, title, summary (= subtitle), blocks: [report_blocks rows by pos]}`
  plus what the report page derives its feed from (TS `outputs.derive`): `node`, `sessions` (the topic's), `posts`,
  `results`, `attachments`, `asks`, `intents`, `worktrees`, `build_gates`, `revisions`, `reported` (session.reported
  payloads, newest first) and `chat` (last 6 user / assistant_text transcript entries, oldest first).
  """
  @spec report(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result(map)
  def report(nid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Topics.topic_of(nid, t),
         {:ok, reps} <- Read.rows(tid, "reports", t),
         {:ok, blocks} <- Read.rows(tid, "report_blocks", t) do
      tb = load_tables(tid, t)
      {:ok, report_map(tid, nid, reps, blocks, tb, t) |> Map.merge(report_extras(tid, nid, tb, t))}
    end
  end

  @report_tables ~w(topics posts results attachments asks intents worktrees build_gates report_revisions ledger_entries watches)

  # Each table is copied out of the topic's tables once: the report and its extras share the same posts and
  # results copies (they used to read both twice).
  defp load_tables(tid, t) do
    Map.new(@report_tables, fn
      "watches" -> {"watches", tid |> rep_rows("watches", t) |> seen_status(tid, t)}
      table -> {table, rep_rows(tid, table, t)}
    end)
  end

  # the report's own rows (its posts, results, asks, ...) of the topic's tables
  defp report_map(tid, nid, reps, blocks, tb, t) do
    rep = Enum.find(reps, &(&1["session"] == nid))

    %{
      report: rep,
      title: rep && rep["title"],
      summary: rep && rep["subtitle"],
      blocks: blocks |> Enum.filter(&(&1["session"] == nid)) |> Enum.sort_by(&(&1["pos"] || 0)),
      topic: tid,
      topic_name: tb |> rows_of("topics") |> Enum.find_value(&(&1["id"] == tid && &1["name"])),
      node: node_row(tid, nid, t),
      sessions: slim_sessions(tid, t),
      reports: Enum.map(reps, & &1["session"])
    }
    |> Map.merge(own_rows(tb, nid))
  end

  defp rows_of(tb, table), do: Map.get(tb, table, [])

  defp mine(tb, table, key, nid), do: tb |> rows_of(table) |> Enum.filter(&(&1[key] == nid))

  defp own_rows(tb, nid) do
    posts = mine(tb, "posts", "node", nid)
    results = mine(tb, "results", "node", nid)
    ids = MapSet.new(posts, & &1["id"])
    rids = MapSet.new(results, & &1["post"])

    %{
      posts: posts,
      results: results,
      attachments:
        tb
        |> rows_of("attachments")
        |> Enum.filter(&(MapSet.member?(ids, &1["post"]) or MapSet.member?(rids, &1["post"]))),
      asks:
        tb
        |> rows_of("asks")
        |> Polianka.Projection.Inbox.for_lili()
        |> Enum.filter(&(&1["node"] == nid or &1["session"] == nid))
        |> Enum.map(&Nodes.slim_ask/1),
      intents: mine(tb, "intents", "node", nid),
      worktrees: mine(tb, "worktrees", "node", nid),
      build_gates: mine(tb, "build_gates", "node", nid),
      revisions: mine(tb, "report_revisions", "session", nid) |> Enum.sort_by(&(&1["rev"] || 0), :desc)
    }
  end

  defp node_row(tid, nid, t) do
    case Read.row(tid, "sessions", nid, t) do
      {:ok, %{} = s} -> s
      _ -> nil
    end
  end

  defp slim_sessions(tid, t) do
    case Read.slim_rows(tid, "sessions", t) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp report_extras(_tid, nid, tb, t) do
    rows = fn table -> Map.get(tb, table, []) end

    %{
      reported: reported(nid, t),
      checks: checks(nid, t),
      task: spawn_task(nid, t),
      topic_results: rows.("results"),
      topic_posts: rows.("posts"),
      ledger:
        rows.("ledger_entries")
        |> Enum.filter(&(&1["by_node"] == nid and &1["type"] in ~w(agreement assumption))),
      watches: rows.("watches") |> Enum.filter(&(&1["owner"] == nid)),
      chat: rep_chat(nid, t)
    }
  end

  @doc "Topic Overview raw data (spec 2.3): sessions (with last update), results, posts, attachments, worktrees, reports, now blocks, decisions."
  def overview(tid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, %{sessions: ss}} <- Topics.topic(tid, opts) do
      {:ok,
       %{
         sessions: ss,
         results: rep_rows(tid, "results", t),
         posts: rep_rows(tid, "posts", t),
         attachments: rep_rows(tid, "attachments", t),
         worktrees: rep_rows(tid, "worktrees", t),
         reports: rep_rows(tid, "reports", t),
         blocks: rep_rows(tid, "report_blocks", t) |> Enum.filter(&(&1["kind"] == "now")),
         ledger: rep_rows(tid, "ledger_entries", t) |> Enum.filter(&(&1["type"] in ~w(agreement assumption))),
         themes: rep_rows(tid, "ledger_entries", t) |> Enum.filter(&(&1["type"] == "thread")),
         spawns: spawns(tid, t)
       }}
    end
  end

  # Session id -> %{"task", "thread"} from the topic's spawn events (session rows carry no task text).
  defp spawns(tid, t) do
    sql =
      "SELECT json_extract(payload, '$.session.id'), json_extract(payload, '$.spawn.task'), " <>
        "json_extract(payload, '$.spawn.thread') FROM events WHERE type = 'session.spawned' AND topic = ?1"

    case Read.q(sql, [tid], t) do
      {:ok, rows} -> for [id, task, th] <- rows, is_binary(id), into: %{}, do: {id, %{"task" => task, "thread" => th}}
      _ -> %{}
    end
  end

  defp rep_rows(tid, table, t), do: rows_or_none(Read.rows(tid, table, t), "report table #{table} of topic #{tid}")

  @doc false
  # A table read that failed shows no rows, but says so in the log (a silent empty hid missing claims).
  def rows_or_none({:ok, l}, _what) when is_list(l), do: l

  def rows_or_none(other, what) do
    Logger.warning("#{what} unreadable, showing none: #{inspect(other, limit: 5)}")
    []
  end

  @doc """
  Test runs of a session (spec 8.7), newest first: tool results whose text a fixed parser reads as a test
  summary (pytest, cargo, ExUnit), with the command or intent of their call. `[%{"at", "cmd", "outcome", "failed"}]`.
  """
  def checks(nid, t \\ 2_000) do
    sql =
      "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = 'tool_result' " <>
        "AND (json_extract(data, '$.body.text') LIKE '%passed%' OR json_extract(data, '$.body.text') LIKE '%failed%' " <>
        "OR json_extract(data, '$.body.text') LIKE '%failures%') ORDER BY json_extract(data, '$.ord') DESC LIMIT 300"

    case Read.q(sql, [nid], t) do
      {:ok, rows} -> check_rows(nid, rows, t)
      _ -> []
    end
  end

  defp check_rows(nid, rows, t) do
    res =
      for [d] <- rows,
          e = JSON.decode!(d),
          o = PoliankaWeb.SessionLive.Notes.test_outcome(get_in(e, ["body", "text"])) do
        {e, o}
      end

    cids = for {e, _} <- res, c = get_in(e, ["body", "tool", "call_id"]), is_binary(c), uniq: true, do: c
    calls = check_calls(nid, cids, t)

    for {e, o} <- res do
      cid = get_in(e, ["body", "tool", "call_id"])

      %{
        "at" => e["ts"],
        "cmd" => check_cmd(calls[cid], get_in(e, ["body", "tool", "name"])),
        "outcome" => o,
        "failed" => o =~ "failed"
      }
    end
  end

  defp check_calls(_nid, [], _t), do: %{}

  defp check_calls(nid, cids, t) do
    cids
    |> Enum.chunk_every(200)
    |> Enum.flat_map(fn part ->
      ph = Enum.map_join(1..length(part), ",", &"?#{&1 + 1}")

      sql =
        "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = 'tool_call' " <>
          "AND json_extract(data, '$.body.tool.call_id') IN (#{ph})"

      case Read.q(sql, [nid | part], t) do
        {:ok, rows} ->
          for [d] <- rows,
              e = JSON.decode!(d),
              do: {get_in(e, ["body", "tool", "call_id"]), get_in(e, ["body", "tool", "args"])}

        _ ->
          []
      end
    end)
    |> Map.new()
  end

  @doc "A short label for a test run: the test command line, else the call's intent, else the tool name."
  def check_cmd(args, name) when is_map(args) do
    src = Enum.find_value(["command", "code", "cmd"], &(is_binary(args[&1]) && args[&1])) || ""
    line = src |> String.split("\n") |> Enum.find(&(&1 =~ ~r/\b(mix test|pytest|cargo test|pixi run \S*test)/))
    l = (line && Regex.run(~r/(mix test|pytest|cargo test|pixi run \S*test)[^'"|;&\n]*/, line)) || nil
    s = (l && String.trim(hd(l))) || Polianka.ContextRef.strip(args["intent"]) || to_string(name || "tool")
    if String.length(s) > 70, do: String.slice(s, 0, 69) <> "…", else: s
  end

  def check_cmd(_, name), do: to_string(name || "tool")

  @doc "A session's turn reports (session.reported payloads, `at` filled from the event), newest first."
  def reported(nid, t \\ 2_000) do
    sql = "SELECT ts, payload FROM events WHERE type = 'session.reported' AND node = ?1 ORDER BY rowid DESC"
    reported_rows(Read.q(sql, [nid], t), nid)
  end

  @doc false
  # The rows of a `session.reported` read. A failed read or an undecodable payload is logged (and shows no report).
  def reported_rows({:ok, rows}, nid) do
    for [ts, p] <- rows, do: reported_payload(p, ts, nid)
  end

  def reported_rows({:error, reason}, nid) do
    Logger.warning("reported #{nid}: session.reported read failed, showing none: #{inspect(reason)}")
    []
  end

  defp reported_payload(p, ts, nid) when is_binary(p) do
    case JSON.decode(p) do
      {:ok, m} when is_map(m) ->
        Map.put_new(m, "at", ts)

      other ->
        Logger.warning(
          "reported #{nid}: session.reported at #{ts} is not a JSON object, skipped: #{inspect(other, limit: 3)}"
        )

        %{"at" => ts}
    end
  end

  defp reported_payload(p, ts, _nid), do: Map.put_new(p || %{}, "at", ts)

  @doc """
  A spawned session's task card: the full task text and the spawn's done_when/access, from its
  `session.spawned` event (nil when the session was not spawned with a task).
  """
  def spawn_task(nid, t \\ 2_000) when is_binary(nid) do
    sql =
      "SELECT payload, ts FROM events WHERE type = 'session.spawned' AND " <>
        "json_extract(payload, '$.session.id') = ?1 ORDER BY rowid LIMIT 1"

    case Read.q(sql, [nid], t) do
      {:ok, [[p | ts] | _]} ->
        p =
          if is_binary(p),
            do:
              (case JSON.decode(p) do
                 {:ok, m} when is_map(m) -> m
                 _ -> %{}
               end),
            else: p || %{}

        sp = if is_map(p["spawn"]), do: p["spawn"], else: %{}
        s = if is_map(p["session"]), do: p["session"], else: %{}
        task = sp["task"] || p["task_excerpt"]

        if task in [nil, ""],
          do: nil,
          else: %{
            "task" => to_string(task),
            "done_when" => List.wrap(sp["done_when"]),
            "access" => sp["access"],
            "mode" => s["mode"],
            "role" => s["role"],
            "model" => s["model"],
            "title" => s["title"],
            "at" => List.first(ts)
          }

      _ ->
        nil
    end
  end

  defp rep_chat(nid, t) do
    sql =
      "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND " <>
        "json_extract(data, '$.kind') IN ('user', 'assistant_text') ORDER BY json_extract(data, '$.ord') DESC LIMIT 6"

    case Read.q(sql, [nid], t) do
      {:ok, rows} -> rows |> Enum.map(fn [d] -> d |> JSON.decode!() |> Nodes.clean_entry() end) |> Enum.reverse()
      _ -> []
    end
  end

  @doc false
  # The topic that owns the result comes from the id index; scanning every topic (which starts each server and reads
  # its whole results table) is only the fallback while the boot rebuild of the index is still running.
  def candidate_topics(rid, opts) do
    cond do
      opts[:topic] != nil ->
        [opts[:topic]]

      owner = Indexes.id_topic("results", rid) ->
        [owner]

      Indexes.ready?() ->
        []

      true ->
        case Topics.topics(opts) do
          {:ok, ts} -> Enum.map(ts, & &1.id)
          _ -> []
        end
    end
  end

  @doc "A result by id: scans topics for its row. opts `topic:` narrows the scan."
  def result(rid, opts \\ []) do
    tids = candidate_topics(rid, opts)

    Enum.find_value(tids, {:error, :not_found}, fn tid ->
      case Read.table(tid, "results", opts) do
        {:ok, rs} ->
          case Enum.find(rs, &(&1["id"] == rid)) do
            nil -> nil
            r -> {:ok, Map.put_new(r, "topic", tid)}
          end

        _ ->
          nil
      end
    end)
  end
end
