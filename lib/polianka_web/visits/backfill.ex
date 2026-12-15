defmodule PoliankaWeb.Visits.Backfill do
  @moduledoc """
  Fills the visit history from before it was kept, from every record Polianka has of Lili's past work.

  Two kinds of evidence, split at the first journal ping:

    * journal pings (`Parameters: %{"nid" => .., "visible" => ..}`, one line per visible ping) from the
      first ping the service journal holds on, folded through `PoliankaWeb.Visits.step/4` like live recording;
    * touches before that: Lili acting in a session. Typed input, ask answers, her session actions (spawn,
      complete, resume, reopen, archive, stop, pause, access change), commands with a session node, and
      transcript user entries. They come from the event store, the old TS hub transcript and the user
      messages of pi sessions that belong to a Polianka topic. Duplicates across sources merge in the fold.

  Each run rewrites the days before the cut-off (the first live visit) and keeps everything from the cut-off
  on, so a second run leaves the same meta behind. Session names for historic nids go to `visits_names:<nid>`.

  Run on the live node (every source is read only):

      var/releases/current/bin/polianka rpc 'PoliankaWeb.Visits.Backfill.run(hub_db: "/path/to/hub.db")'

  The old TS hub's `hub.db` comes from `hub_db:` or `POLIANKA_HUB_DB`; without either it is skipped.
  """

  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql
  alias PoliankaWeb.Visits

  @ping ~r/^(\S+)\s.*Parameters: %\{"nid" => "([^"]+)", "view" => "[^"]*", "visible" => (true|false)\}/
  @cmd "journalctl --user -u polianka-elixir --no-pager -o short-iso | grep -a 'Parameters: %{\"nid\" => .*\"visible\" =>'"
  @cut_key "visits_backfill:before"
  @names_prefix "visits_names:"
  @store_types ~w(input.received ask.answered command.created user session.spawned session.completed
    session.resumed session.reopened session.archived session.stopped session.paused session.access_changed
    topic.hello)
  @hub_sessions "SELECT s.id, s.name, s.title, s.depth, t.name FROM sessions s LEFT JOIN topics t ON t.id = s.topic"
  @hub_transcript "SELECT node, ts, body FROM transcript_entries WHERE role = 'user' ORDER BY ts, rowid"
  @delegated "Begin your task"

  @doc "Pings `{unix, nid, visible?}` in the order given, from journal lines in `short-iso` form."
  def parse(lines) do
    for line <- lines,
        [_, ts, nid, vis] <- [Regex.run(@ping, line)],
        t = unix(ts),
        t != nil,
        do: {t, nid, vis == "true"}
  end

  @doc "Fold pings into visits `[[start, secs, nid]]` the way live recording does, keeping starts before `before`."
  def visits(pings, before \\ 4_102_444_800) do
    pings
    |> Enum.filter(fn {t, _, _} -> t < before end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce([], fn {t, nid, vis}, acc ->
      case Visits.step(List.first(acc), nid, vis, t) do
        {nil, _} -> acc
        {v, true} -> [v | acc]
        {v, false} -> [v | tl(acc)]
      end
    end)
    |> Enum.reverse()
  end

  @doc """
  Visits from journal `pings` at or after `from` and from `touches` (`{unix, nid}`) before `from`, folded
  together in time order and kept before `before`. A touch on a covered day adds nothing once the pings exist.
  """
  def fold(pings, touches, from, before) do
    pre = for {t, nid} <- touches, t < from, do: {t, nid, true}
    post = for {t, nid, vis} <- pings, t >= from, do: {t, nid, vis}

    (pre ++ post)
    |> Enum.sort_by(&elem(&1, 0))
    |> visits(before)
  end

  @doc "Lili's touch of a session: the session node of a stored event she caused, else nil."
  def touch(type, node, p) do
    nid =
      case type do
        "user" -> if p["actor"] == "human", do: p["sid"] || p["session_id"] || node
        "ask.answered" -> if get_in(p, ["answer", "actor"]) == "human", do: node
        _ -> if p["actor"] == "human", do: node
      end

    if is_binary(nid) and nid != "", do: nid
  end

  @doc "Touches `{unix, nid}` from stored event rows `[type, node, ts, topic, payload]`."
  def store_touches(rows) do
    Enum.flat_map(rows, fn [type, node, ts, _topic, payload] ->
      with true <- type != "topic.hello",
           nid when is_binary(nid) <- touch(type, node, decode(payload)),
           t when is_integer(t) <- unix(ts) do
        [{t, nid}]
      else
        _ -> []
      end
    end)
  end

  @doc """
  Session names from stored rows: `%{nid => [topic, name, is_manager]}`, from `session.spawned` payloads
  and the topic names in `topic.hello`.
  """
  def store_names(rows) do
    topics =
      for [type, _node, _ts, topic, payload] <- rows, type == "topic.hello", into: %{} do
        {topic, get_in(decode(payload), ["topic", "name"])}
      end

    for [type, node, _ts, topic, payload] <- rows, type == "session.spawned", reduce: %{} do
      acc ->
        s = decode(payload)["session"] || %{}
        id = s["id"] || node
        name = s["name"]

        if is_binary(id) and is_binary(name) and name != "" do
          Map.put(acc, id, [topics[topic] || "", name, s["depth"] == 0])
        else
          acc
        end
    end
  end

  @doc "Touches `{unix, nid}` from old TS hub transcript rows `[node, ts, body]`, and the delegated prompts left out."
  def hub_touches(rows) do
    {touches, skipped} =
      Enum.reduce(rows, {[], 0}, fn [node, ts, body], {acc, skipped} ->
        text = body_text(body)
        t = unix(ts)

        cond do
          String.starts_with?(text, @delegated) -> {acc, skipped + 1}
          is_integer(t) and is_binary(node) -> {[{t, node} | acc], skipped}
          true -> {acc, skipped}
        end
      end)

    {Enum.reverse(touches), skipped}
  end

  @doc "Session names from old TS hub session rows `[id, name, title, depth, topic_name]`."
  def hub_names(rows) do
    for [id, name, title, depth, topic] <- rows, n = name || title, is_binary(n) and n != "", into: %{} do
      {id, [topic || "", n, depth == 0]}
    end
  end

  @doc """
  Pi sessions of Polianka topics under `dirs`: `{touches, names}`. A session file counts when it holds a
  `polianka.topic` entry; its header id is the nid and each user message is a touch.
  """
  def pi_sources(dirs) do
    dirs
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.jsonl")))
    |> Enum.reduce({[], %{}}, fn file, {touches, names} ->
      case pi_session(file) do
        nil ->
          {touches, names}

        {id, topic, excerpt, times} ->
          {Enum.map(times, &{&1, id}) ++ touches, Map.put(names, id, [topic, excerpt, false])}
      end
    end)
  end

  @doc "Stored names for historic sessions, `%{nid => [topic, name, is_manager]}`."
  def stored_names do
    case PoliankaWeb.Read.q("SELECT k, v FROM meta WHERE k LIKE 'visits_names:%'", [], 5_000) do
      {:ok, rows} ->
        for [k, v] <- rows, {:ok, [_, _, _] = n} <- [JSON.decode(v || "")], into: %{} do
          {String.replace_prefix(k, @names_prefix, ""), n}
        end

      _ ->
        %{}
    end
  end

  @doc """
  Read the sources and store the visits. Options: `:lines` (journal lines, for tests), `:before` (cut-off unix
  seconds, default the remembered one, else the first live visit), `:touches` and `:names` (given instead of
  reading the stores, for tests), `:hub_db`, `:pi_dirs`. Returns `{:ok, counts}` or `{:error, reason}` with
  nothing written.
  """
  def run(opts \\ []) do
    lines = opts[:lines] || journal()
    pings = parse(lines)

    with {:ok, before} <- before(opts),
         {:ok, src} <- sources(opts) do
      from = opts[:from] || first_ping(pings) || before
      list = fold(pings, src.touches, from, before)
      Visits.put_before(list, before)
      names = write_names(list, src.names)

      {:ok, counts(list, pings, src, before, from, names)}
    end
  end

  defp counts(list, pings, src, before, from, names) do
    %{
      visits: length(list),
      days: list |> Enum.map(&Visits.day_of(hd(&1))) |> Enum.uniq() |> length(),
      sessions: list |> Enum.map(&Enum.at(&1, 2)) |> Enum.uniq() |> length(),
      seconds: Enum.sum(for [_, s, _] <- list, do: s),
      before: before,
      from: from,
      pings: Enum.count(pings, fn {t, _, _} -> t < before end),
      touches: src.counts,
      names: names
    }
  end

  defp sources(opts) do
    if opts[:touches] do
      {:ok, %{touches: opts[:touches], names: opts[:names] || %{}, counts: %{injected: length(opts[:touches])}}}
    else
      with {:ok, rows} <- store_rows(opts[:store_db]),
           {:ok, tr, hub_s} <- hub_rows(opts[:hub_db]) do
        {hub_t, skipped} = hub_touches(tr)
        {pi_touches, pi_names} = pi_sources(opts[:pi_dirs] || pi_dirs())
        store_t = store_touches(rows)

        {:ok,
         %{
           touches: Enum.sort_by(store_t ++ hub_t ++ pi_touches, &elem(&1, 0)),
           names: pi_names |> Map.merge(store_names(rows)) |> Map.merge(hub_names(hub_s)),
           counts: %{
             store_rows: length(rows),
             store_touches: length(store_t),
             hub_transcript: length(hub_t),
             hub_delegated_skipped: skipped,
             pi_sessions: map_size(pi_names),
             pi_touches: length(pi_touches)
           }
         }}
      end
    end
  end

  defp store_rows(nil) do
    case PoliankaWeb.Read.q(store_sql(), [], 120_000) do
      {:ok, rows} -> {:ok, rows}
      {:error, reason} -> {:error, {:store, reason}}
    end
  end

  defp store_rows(path), do: with_db(path, &Sql.all(&1, store_sql()))

  defp store_sql do
    types = Enum.map_join(@store_types, ",", &"'#{&1}'")
    "SELECT type, node, ts, topic, payload FROM events WHERE type IN (#{types}) ORDER BY ts, rowid"
  end

  defp hub_rows(path) do
    case path || System.get_env("POLIANKA_HUB_DB") do
      # no old TS hub to read: nothing from it
      p when p in [nil, ""] -> {:ok, [], []}
      p -> hub_rows_at(p)
    end
  end

  defp hub_rows_at(path) do
    with_db(path, fn db ->
      with {:ok, tr} <- Sql.all(db, @hub_transcript),
           {:ok, ss} <- Sql.all(db, @hub_sessions),
           do: {:ok, tr, ss}
    end)
  end

  # Runs `fun` on a read-only handle to the sqlite file at `path`, then closes it.
  defp with_db(path, fun) do
    if File.exists?(path) do
      with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
        try do
          fun.(db)
        after
          Sqlite3.close(db)
        end
      end
    else
      {:error, {:missing, path}}
    end
  end

  defp pi_dirs do
    case System.get_env("PI_CODING_AGENT_SESSION_DIR") do
      d when d in [nil, ""] -> [Path.join(System.user_home!(), ".pi/agent/sessions")]
      d -> [d]
    end
  end

  defp pi_session(file) do
    text = File.read!(file)

    if String.contains?(text, "\"polianka.topic\"") do
      objs =
        for line <- String.split(text, "\n", trim: true),
            {:ok, %{} = o} <- [JSON.decode(line)],
            do: o

      id = Enum.find_value(objs, &(&1["type"] == "session" && &1["id"]))
      topic = Enum.find_value(objs, "", &(&1["customType"] == "polianka.topic" && get_in(&1, ["data", "name"])))

      users =
        for %{"type" => "message", "timestamp" => ts, "message" => %{"role" => "user"} = m} <- objs,
            t = unix(ts),
            t != nil,
            do: {t, message_text(m)}

      if is_binary(id) do
        excerpt = users |> Enum.map(&elem(&1, 1)) |> Enum.find("", &(&1 != "")) |> String.slice(0, 60)
        {id, topic, if(excerpt == "", do: "pi session", else: excerpt), Enum.map(users, &elem(&1, 0))}
      end
    end
  end

  defp message_text(%{"content" => content}) when is_binary(content), do: String.trim(content)

  defp message_text(%{"content" => parts}) when is_list(parts) do
    parts
    |> Enum.find_value("", fn
      %{"type" => "text", "text" => t} when is_binary(t) -> String.trim(t)
      _ -> nil
    end)
  end

  defp message_text(_), do: ""

  defp body_text(body) do
    case JSON.decode(body || "") do
      {:ok, %{"text" => t}} when is_binary(t) -> t
      _ -> ""
    end
  end

  defp write_names(list, names) do
    ids = list |> Enum.map(&Enum.at(&1, 2)) |> Enum.uniq() |> Enum.sort()
    written = for id <- ids, v = Map.get(names, id), v != nil, do: {id, v}

    for {id, v} <- written, do: persist(@names_prefix <> id, JSON.encode!(v))

    length(written)
  end

  defp persist(k, v) do
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      Polianka.Safe.run(
        :visits_backfill_persist,
        fn -> Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), k, v) end,
        nil
      )
    end)

    :ok
  end

  defp first_ping([]), do: nil
  defp first_ping(pings), do: pings |> Enum.map(&elem(&1, 0)) |> Enum.min()

  defp decode(payload) when is_binary(payload) do
    case JSON.decode(Polianka.EventStore.Reader.payload(payload)) do
      {:ok, %{} = p} -> p
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  defp before(opts), do: if(opts[:before], do: {:ok, opts[:before]}, else: cutoff())

  # a failed read of the remembered cut is an error, not "never ran": guessing a new cut would be saved and
  # move the boundary between backfilled and live visits for good
  defp cutoff do
    store = Polianka.Topic.store()

    case safe_meta_get(store) do
      {:ok, v} when is_binary(v) ->
        {:ok, String.to_integer(v)}

      {:ok, nil} ->
        t =
          case Visits.all() do
            [[s | _] | _] -> s
            _ -> System.os_time(:second)
          end

        store.meta_put(Polianka.Topic.store_name(), @cut_key, Integer.to_string(t))
        {:ok, t}

      _ ->
        {:error, :cutoff_unreadable}
    end
  end

  defp safe_meta_get(store) do
    store.meta_get(Polianka.Topic.store_name(), @cut_key)
  catch
    :exit, e -> {:error, e}
  end

  defp journal do
    case System.cmd("sh", ["-c", @cmd], stderr_to_stdout: true) do
      {out, _} -> String.split(out, "\n", trim: true)
    end
  end

  defp unix(nil), do: nil

  defp unix(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt)
      _ -> nil
    end
  end
end
