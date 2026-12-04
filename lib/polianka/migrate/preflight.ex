defmodule Polianka.Migrate.Preflight do
  @moduledoc """
  Preflight of the migration window: every topic at once, all or nothing, and it changes nothing. `run/1` returns
  `%{ok?, items}`; each item is `%{scope, check, ok?, kind, detail}` where `scope` is `"all"` or a topic id and
  `kind` is `:hard` or `:tui` (`--ignore-tuis` downgrades only the TUI items). `wait/2` repeats the run every
  few seconds until it is clean or the deadline passes. It never stops, signals or closes anything.

  Options (all with live defaults): `live` (a `Polianka.Migrate.Live` module), `store`, `topics_dir`, `data_dir`,
  `release_dir`, `backup_dir`, `presence_dir`, `pjcode` (path), `node_bin` (path; the node checks of `NodeCheck` take more), `free_fun` (bytes free), `procs_fun` (run dir to
  child processes), `holders_fun` (topic.db path to `LockHolders` holders), `ignore_tuis`, `now_ms`.
  """
  require Logger
  alias Polianka.EventStore.LockHolders
  alias Polianka.Flags
  alias Polianka.Jcode.{Builds, Daemon}
  alias Polianka.Migrate.{Live, NodeCheck}
  alias Polianka.Topic.Owner, as: TopicOwner
  alias Polianka.TopicLink.{Catalog, Owner}
  alias Polianka.TopicNode.{Flock, Holders, Paths}

  @presence_ttl_ms 20_000
  @backup_max_age_ms 6 * 3_600_000
  @clean_states [nil, "idle", "aborted", "rolled_back"]

  @doc "Run all checks once."
  def run(opts \\ []) do
    live = Keyword.get(opts, :live, Live)
    topics = live.topics()

    opts =
      opts
      |> Keyword.put(:job_index, job_index(topics, opts))
      |> Keyword.put(:proc_index, proc_index(topics, live, opts))

    items =
      global(opts) ++
        presence_items(opts) ++
        Enum.flat_map(topics, &topic_items(&1, live, opts))

    items = if opts[:ignore_tuis], do: Enum.map(items, &ignore_tui/1), else: items
    %{ok?: Enum.all?(items, & &1.ok?), items: items, topics: topics}
  end

  @doc "Repeat `run/1` every `poll_ms` (default 5 s) until clean or `wait_ms` is over; returns the last result."
  def wait(opts, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    loop(opts, deadline)
  end

  defp loop(opts, deadline) do
    res = run(opts)

    if res.ok? or System.monotonic_time(:millisecond) >= deadline do
      res
    else
      receive do
      after
        opts[:poll_ms] || 5_000 -> loop(opts, deadline)
      end
    end
  end

  @doc "The failing items as readable lines."
  def lines(%{items: items}) do
    for %{ok?: false} = i <- items, do: "#{i.scope}: #{i.check}: #{i.detail}"
  end

  @doc "Facts the operator should see that do not block: the cluster jobs the window leaves running."
  def notes(%{items: items}) do
    for %{kind: :note} = i <- items, do: "#{i.scope}: #{i.check}: #{i.detail}"
  end

  defp ignore_tui(%{kind: :tui, ok?: false} = i), do: %{i | ok?: true, detail: i.detail <> " (ignored)"}
  defp ignore_tui(i), do: i

  @doc "Where the topic dirs go: `topics_dir`, else POLIANKA_TOPICS_DIR, else `<data dir>/topics`."
  def topics_dir(opts) do
    opts[:topics_dir] || System.get_env("POLIANKA_TOPICS_DIR") ||
      Path.join(opts[:data_dir] || Polianka.Config.get(:data_dir), "topics")
  end

  defp item(scope, check, ok?, detail, kind \\ :hard),
    do: %{scope: scope, check: check, ok?: ok?, kind: kind, detail: detail}

  # -- checks that concern the whole move

  defp global(opts) do
    data = opts[:data_dir] || Polianka.Config.get(:data_dir)
    dir = topics_dir(opts)

    [
      window_state(opts),
      same_fs(data, dir),
      local_disk(dir),
      free_space(data, opts),
      release_pinned(opts),
      pjcode(opts),
      backup(opts),
      topic_db_holders(dir, opts)
    ] ++ NodeCheck.items(opts, dir)
  end

  defp window_state(opts) do
    row = Catalog.window_get(opts[:store] || Polianka.EventStore)
    state = row && row["state"]
    item("all", "window", state in @clean_states, "window state is #{inspect(state)}: a window already ran or is open")
  end

  defp same_fs(data, dir) do
    case {File.stat(data), File.stat(nearest(dir))} do
      {{:ok, a}, {:ok, b}} ->
        same = {a.major_device, a.minor_device} == {b.major_device, b.minor_device}
        item("all", "same filesystem", same, "#{dir} must be on the same filesystem as #{data} (blobs are hardlinked)")

      _ ->
        item("all", "same filesystem", false, "cannot stat #{data} or #{dir}")
    end
  end

  defp local_disk(dir) do
    case Paths.check_local_disk(nearest(dir)) do
      :ok -> item("all", "local disk", true, "")
      {:error, {:remote_fs, type, mount}} -> item("all", "local disk", false, "#{dir} is on #{type} (#{mount})")
    end
  end

  defp free_space(data, opts) do
    need = trunc(file_size(Path.join(data, "core.db")) * 1.2)
    free = (opts[:free_fun] || (&df/1)).(data)

    item(
      "all",
      "disk space",
      is_integer(free) and free >= need,
      "need #{mb(need)} MB (core.db plus 20%), #{if is_integer(free), do: mb(free), else: "?"} MB free"
    )
  end

  defp release_pinned(opts) do
    case opts[:release_dir] || System.get_env("RELEASE_ROOT") do
      nil -> item("all", "release pinned", false, "no release directory known (not a release run)")
      dir -> item("all", "release pinned", pin(dir), "could not take a shared lock on #{dir}/.in-use")
    end
  end

  # The pin is a shared flock on the release's `.in-use`, taken here once per process and kept until that process ends:
  # in a window that is the whole run, so the janitor leaves the release the nodes start from alone.
  defp pin(dir) do
    path = Path.join(dir, ".in-use")
    key = {__MODULE__, :pin, path}

    with nil <- Process.get(key),
         {:ok, port} <- take_pin(path) do
      Process.put(key, port)
      true
    else
      port when is_port(port) -> true
      _ -> false
    end
  end

  defp take_pin(path) do
    Flock.take(path, mode: :shared, wait_ms: 2_000)
  rescue
    e ->
      Logger.warning("migration preflight: cannot pin #{path}: #{Exception.message(e)}")
      {:error, e}
  end

  defp pjcode(opts) do
    want = Owner.pjcode_version()
    got = pjcode_version(opts[:pjcode] || System.find_executable("pjcode"))

    item(
      "all",
      "pjcode version",
      is_integer(got) and got >= want,
      "pjcode --version says #{inspect(got)}, need #{want}"
    )
  end

  defp pjcode_version(exe) when is_binary(exe) do
    with true <- File.regular?(exe),
         {out, 0} <- System.cmd(exe, ["--version"], env: [], stderr_to_stdout: true),
         [_, n] <- Regex.run(~r/pjcode\s+(\d+)/, out) do
      String.to_integer(n)
    else
      _ -> nil
    end
  end

  defp pjcode_version(_), do: nil

  defp backup(opts) do
    dir = opts[:backup_dir] || Polianka.Config.get(:backup_dir) || ""
    now = opts[:now_ms] || System.os_time(:millisecond)

    fresh =
      for f <- Path.wildcard(Path.join(dir, "core-*.db.zst")),
          {:ok, st} <- [File.stat(f, time: :posix)],
          st.size > 0,
          now - st.mtime * 1000 <= @backup_max_age_ms,
          do: f

    item("all", "core.db backup", fresh != [], "no non-empty core backup under 6 h old in #{dir}")
  end

  # Another OS process with a connection on a topic.db (an agent kernel, a sqlite3 shell) keeps that topic's node
  # from opening its store: name them before the window starts. The topic's own node (its lease pid) is fine.
  defp topic_db_holders(dir, opts) do
    held = LockHolders.foreign(dir, Keyword.take(opts, [:holders_fun, :locks, :proc]))
    detail = Enum.map_join(held, "; ", fn {t, h} -> "#{t}: #{LockHolders.describe(h)}" end)
    item("all", "topic.db holders", held == [], "topic.db held by " <> detail)
  end

  # -- TUIs seen through presence files (not tied to one topic: a file is per cwd and slug)

  defp presence_items(opts) do
    dir = opts[:presence_dir] || Holders.default_presence_dir()
    now = opts[:now_ms] || System.os_time(:millisecond)

    for f <- Path.wildcard(Path.join(dir, "*/*")),
        pid = f |> Path.extname() |> String.trim_leading("."),
        Holders.alive?(pid),
        Holders.presence_fresh?(dir, pid, @presence_ttl_ms, now) do
      item("all", "open TUI", false, "pid #{pid} holds #{Path.basename(Path.dirname(f))}", :tui)
    end
  end

  # -- per topic

  # One walk of /proc for every run dir of every topic (a walk per run dir took 4 to 33 s each on the live
  # machine). If the walk fails the index is nil and each run dir is scanned on its own, as before: a failed
  # scan must never turn into "no child processes".
  defp proc_index(topics, live, opts) do
    if opts[:procs_fun] do
      nil
    else
      runs = topics |> Enum.flat_map(&live.run_dirs/1) |> Enum.uniq()
      (opts[:procs_by_run_fun] || (&Daemon.procs_by_run/1)).(runs)
    end
  catch
    kind, reason ->
      Logger.warning(
        "migration preflight: one-pass process scan failed, scanning per run dir: #{inspect({kind, reason})}"
      )

      nil
  end

  defp indexed_procs(nil), do: &Daemon.child_procs/1
  defp indexed_procs(index), do: fn run -> Daemon.child_procs(run, Map.get(index, run, [])) end

  defp topic_items(topic, live, opts) do
    sessions = live.sessions(topic)
    procs = opts[:procs_fun] || indexed_procs(opts[:proc_index])

    starting = for s <- sessions, s["status"] == "starting", do: s["id"]

    busy =
      for run <- live.run_dirs(topic), {pid, cmd} <- Builds.blocking_procs(run, procs) do
        "#{pid} #{String.slice(cmd, 0, 60)}"
      end

    [
      item(topic, "local", TopicOwner.local?(topic), "topic is not on this node"),
      item(
        topic,
        "strict_no_autostart",
        Flags.on?(topic, :strict_no_autostart),
        "flag strict_no_autostart is off for this topic"
      ),
      item(
        topic,
        "topic dir free",
        not File.exists?(Path.join(topics_dir(opts), topic)),
        "#{topics_dir(opts)}/#{topic} exists"
      ),
      item(topic, "sessions starting", starting == [], "starting: " <> Enum.join(starting, ", ")),
      item(topic, "child processes", busy == [], "blocking: " <> Enum.join(busy, "; ")),
      item(topic, "lease", not live.attached?(topic), "a TUI holds the topic lease", :tui)
    ] ++ job_notes(topic, opts)
  end

  # Cluster jobs (bsub through the broker) that are still open. Closing sessions does not end them, so the
  # window leaves them running; they are only listed here so nobody is surprised. The note must never break or
  # slow the preflight: every topic is read in one bounded task, and anything that goes wrong (a record of an
  # odd shape, a busy broker) becomes a "jobs: unknown" note.
  @jobs_budget_ms 5_000

  defp job_index(topics, opts) do
    fun = opts[:jobs_fun] || (&open_jobs/1)
    budget = opts[:jobs_budget_ms] || @jobs_budget_ms

    task =
      Task.async(fn ->
        for t <- topics, into: %{} do
          {t, safe(fun, t)}
        end
      end)

    case Task.yield(task, budget) || Task.shutdown(task, :brutal_kill) do
      {:ok, index} -> index
      _ -> Map.new(topics, &{&1, :unknown})
    end
  end

  defp safe(fun, topic) do
    case fun.(topic) do
      list when is_list(list) -> {:ok, list}
      _ -> :unknown
    end
  catch
    kind, reason ->
      Logger.warning("migration preflight: job list of #{topic} unreadable: #{inspect({kind, reason})}")
      :unknown
  end

  defp job_notes(topic, opts) do
    case Map.get(opts[:job_index] || %{}, topic, {:ok, []}) do
      {:ok, []} ->
        []

      {:ok, jobs} ->
        [
          item(
            topic,
            "open cluster jobs",
            true,
            "still running, the window does not touch them: " <> Enum.join(jobs, "; "),
            :note
          )
        ]

      :unknown ->
        [
          item(
            topic,
            "open cluster jobs",
            true,
            "jobs: unknown (the broker could not be read), the window does not touch them",
            :note
          )
        ]
    end
  end

  @doc false
  def open_jobs(topic, server \\ Polianka.Broker) do
    case Polianka.Broker.jobs(server, {:topic, topic}) do
      list when is_list(list) ->
        for %{} = j <- list,
            j["jobs_ended"] in [nil, false],
            [_ | _] = ids <- [j["job_ids"]],
            do: "#{Enum.map_join(ids, ",", &show/1)} (#{show(j["id"])})"

      _ ->
        raise "broker answered something else than a job list"
    end
  end

  defp show(v) when is_binary(v) or is_integer(v), do: to_string(v)
  defp show(v), do: inspect(v)

  defp nearest(path) do
    cond do
      File.exists?(path) -> path
      path in ["/", "."] -> path
      true -> nearest(Path.dirname(path))
    end
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: n}} -> n
      _ -> 0
    end
  end

  defp df(dir) do
    with {out, 0} <- System.cmd("df", ["-Pk", dir], env: [], stderr_to_stdout: true),
         [_h, line | _] <- String.split(out, "\n", trim: true),
         [_, _, _, avail | _] <- String.split(line) do
      String.to_integer(avail) * 1024
    else
      _ -> nil
    end
  end

  defp mb(n), do: div(n, 1_048_576)
end
