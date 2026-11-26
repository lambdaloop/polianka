defmodule Polianka.Jcode.Daemon do
  @moduledoc """
  Starts a private jcode daemon detached from this node (setsid, own process
  group, pid file), so a node restart never kills it. Reuses a live one.

  Each daemon also moves into its own cgroup leaf beside the node's unit
  (`user@<uid>.service/polianka-jcode/jcode-<hash>`) before exec, so the node's
  unit cgroup holds only the node: a unit stop (KillMode=process) no longer has
  to walk every daemon, sandbox and kernel. If the move is refused the daemon
  stays in the node's cgroup and the daemon log says so.
  """
  require Logger
  alias Polianka.Fs
  alias Polianka.Jcode.LaunchGate

  @doc "This edge's marker, set as POLIANKA_EDGE on every daemon it launches."
  def edge_id do
    Polianka.Config.get(:edge_id) ||
      (Polianka.Config.get(:edge_link) || [])[:edge] ||
      (Polianka.Config.get(:edge_runtime) || [])[:edge] ||
      to_string(node())
  end

  def paths(run), do: %{api: Path.join(run, "jcode-api.sock"), main: Path.join(run, "jcode.sock"), pid: Path.join(run, "bridge.pid"), log: Path.join(run, "bridge.log"), bin: Path.join(run, "bridge.bin")}

  @doc """
  The jcode binary to launch: `config :polianka, :jcode_bin` (what a deploy
  repoints) wins over the session's own `opt`, then `jcode` on PATH.
  """
  def configured_bin(opt \\ nil), do: Polianka.Config.get(:jcode_bin) || opt || System.find_executable("jcode")

  @doc """
  Identity of a binary file: device, inode, size and mtime of what the path
  resolves to (symlinks followed). A deploy that repoints a symlink, changes
  the configured path or replaces the file changes it. `nil` when unreadable.
  """
  def bin_id(nil), do: nil
  def bin_id(bin) do
    case File.stat(bin, time: :posix) do
      {:ok, st} -> "#{st.major_device}:#{st.minor_device}:#{st.inode}:#{st.size}:#{st.mtime}"
      _ -> nil
    end
  end

  @doc "Identity of the binary this run's daemon was launched from (`nil` if unknown, e.g. launched by older code)."
  def launched_bin_id(run) do
    case File.read(paths(run).bin) do
      {:ok, id} -> String.trim(id)
      _ -> nil
    end
  end

  @doc """
  True when the daemon of `run` was launched from another binary than `bin`
  resolves to now. Unknown on either side (no record, unreadable file) is
  not stale: never replace a daemon on a guess.
  """
  def stale_bin?(run, bin) do
    with old when is_binary(old) <- launched_bin_id(run), new when is_binary(new) <- bin_id(bin) do
      old != new
    else
      _ -> false
    end
  end

  @doc """
  One probe of the API socket: `:up`, `:down` (no socket file, or nobody
  listening: safe to relaunch) or `:unknown` (slow or other error: the daemon
  may be busy, never kill it on this).
  """
  def probe(run, timeout \\ 1000) do
    case :gen_tcp.connect({:local, paths(run).api}, 0, [:binary, active: false], timeout) do
      {:ok, s} -> :gen_tcp.close(s); :up
      {:error, e} when e in [:enoent, :econnrefused] -> :down
      {:error, _} -> :unknown
    end
  end

  def alive?(run), do: probe(run) == :up

  @doc """
  Reuse a live daemon or launch one. A daemon is relaunched only when it is
  provably gone (socket missing or refused, or its bridge pid no longer runs
  with the recorded start time). With `ping: true` (v2) the socket probe is followed by
  one ready + ping answered within `opts[:ping_ms]` (default 10 s), no retry loop. Only when
  that failed and the daemon showed no activity (log and socket untouched) is the
  pid-file bridge (identity verified) stopped, SIGTERM then SIGKILL, and
  replaced; otherwise `{:error, :daemon_unresponsive}` and nothing is killed.
  Serialized per run dir by a bounded :global lock plus a lease file in the run
  dir (other OS processes), so two callers never launch twice.
  """
  def ensure(opts) do
    run = opts[:run]
    retries = opts[:lock_retries] || 60
    try do
      case :global.trans({{__MODULE__, run}, self()}, fn -> with_lease(opts, fn -> ensure_locked(opts) end) end, [node()], retries) do
        :aborted -> {:error, :locked}
        res -> res
      end
    rescue
      e -> Logger.error("daemon ensure #{run}: #{Exception.message(e)}"); {:error, {:ensure_failed, Exception.message(e)}}
    end
  end

  @lease "ensure.lease"

  @doc false
  def lease_path(run), do: Path.join(run, @lease)

  # Lease file: "<os pid> <start time> <unix ms>". Another live holder with a
  # fresh lease blocks us (polled up to lease_wait_ms); a dead or stale holder
  # is taken over.
  defp with_lease(opts, fun) do
    run = opts[:run]
    File.mkdir_p(run)
    deadline = now() + (opts[:lease_wait_ms] || 60_000)
    case acquire_lease(run, opts[:lease_ms] || 120_000, deadline) do
      :ok ->
        try do
          fun.()
        after
          release_lease(run)
        end
      :timeout -> {:error, :locked}
    end
  end

  defp acquire_lease(run, ttl, deadline) do
    me = System.pid()
    {:ok, my_st} = start_time(me)
    mine = "#{me} #{my_st}"
    held =
      case File.read(lease_path(run)) do
        {:ok, txt} ->
          case String.split(String.trim(txt)) do
            [pid, st, at] ->
              holder = "#{pid} #{st}"
              fresh = case Integer.parse(at) do
                {t, ""} -> System.os_time(:millisecond) - t < ttl
                _ -> false
              end
              holder != mine and fresh and start_time(pid) == {:ok, st}
            _ -> false
          end
        _ -> false
      end
    cond do
      not held ->
        case File.write(lease_path(run), "#{mine} #{System.os_time(:millisecond)}\n") do
          :ok -> :ok
          {:error, e} -> Logger.warning("daemon lease #{run}: #{inspect(e)}"); :ok
        end
      now() > deadline -> :timeout
      true -> Process.sleep(100); acquire_lease(run, ttl, deadline)
    end
  end

  defp release_lease(run) do
    me = System.pid()
    case File.read(lease_path(run)) do
      {:ok, txt} -> if hd(String.split(txt, " ", parts: 2)) == me, do: File.rm(lease_path(run))
      _ -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @ping_ms 10_000
  defp ensure_locked(opts), do: probe_once(opts, activity(opts[:run]))

  # H6: one socket probe (is a daemon there at all) and, with `ping: true`, one ready + ping with a deadline
  # (`ping_ms`) for "is it answering". No retry loop: an unanswered ping on a live bridge whose log and socket
  # did not move during the deadline is the only thing that replaces a daemon.
  defp probe_once(opts, act0) do
    run = opts[:run]
    case (opts[:probe_fun] || &probe/2).(run, opts[:probe_ms] || 1000) |> pinged(opts) do
      :up ->
        case stale_sandbox(opts) do
          nil -> {:ok, :reused}
          why ->
            # the sandbox is fixed at launch: a live daemon whose spec differs from the session's
            # current access would keep the old binds (a granted path stays read-only)
            Logger.info("daemon ensure #{run}: sandbox spec differs (#{why}); relaunching")
            note_lost(run, "its sandbox changed (#{why})")
            (opts[:reap_fun] || &reap/1).(run)
            with {:ok, _} <- (opts[:launch_fun] || &launch/1).(opts), do: {:ok, :respec}
        end
      :down -> launch(opts)
      :unknown ->
        cond do
          not bridge_running?(run) -> launch(opts)
          activity(run) != act0 -> {:error, :daemon_unresponsive}
          true ->
            # the probe (or ping) went unanswered for its whole deadline and nothing moved
            case stop_pid_bridge(run, opts) do
              [] -> {:error, :daemon_unresponsive}
              _ -> launch(opts)
            end
        end
    end
  end

  defp pinged(:up, opts) do
    if opts[:ping] == true, do: ping(opts[:run], opts[:ping_ms] || @ping_ms), else: :up
  end
  defp pinged(other, _opts), do: other

  @doc """
  H6 liveness: hello asking for `ready`, then one `ping` answered by `pong`, all within `ms`.
  `:up`, `:down` (no socket / refused) or `:unknown` (no answer in time, never a reason to kill on its own).
  """
  def ping(run, ms \\ @ping_ms) do
    case :gen_tcp.connect({:local, paths(run).api}, 0, [:binary, active: false, packet: :line, buffer: 1_048_576], ms) do
      {:ok, s} ->
        res = ping_exchange(s, now() + ms)
        :gen_tcp.close(s)
        res
      {:error, e} when e in [:enoent, :econnrefused] -> :down
      {:error, _} -> :unknown
    end
  end

  defp ping_exchange(s, deadline) do
    hello = %{v: 1, id: 1, req: "hello", min_version: 1, max_version: 1, client: "polianka-elixir/probe", caps_wanted: ["ready"]}
    with :ok <- :gen_tcp.send(s, JSON.encode!(hello) <> "\n"),
         :ok <- await(s, deadline, 1),
         :ok <- :gen_tcp.send(s, JSON.encode!(%{v: 1, id: 2, req: "ping"}) <> "\n"),
         :ok <- await(s, deadline, 2) do
      :up
    else
      _ -> :unknown
    end
  end

  # read lines until the reply to request `id` (ready and other events pass)
  defp await(s, deadline, id) do
    case :gen_tcp.recv(s, 0, max(deadline - now(), 0)) do
      {:ok, line} ->
        case JSON.decode(line) do
          {:ok, %{"reply_to" => ^id, "ev" => ev}} when ev in ["hello_ok", "pong"] -> :ok
          {:ok, %{"reply_to" => ^id}} -> :error
          _ -> await(s, deadline, id)
        end
      _ -> :error
    end
  end

  # size and mtime of the log and the API socket: a daemon that writes or
  # touches either during the window is busy, not hung
  defp activity(run) do
    p = paths(run)
    for f <- [p.log, p.api] do
      case File.stat(f, time: :posix) do
        {:ok, st} -> {st.size, st.mtime}
        _ -> nil
      end
    end
  end

  @doc """
  The pid-file bridge as `[{pid, start}]` when it is provably this run's bridge
  (start time matches the record, cmdline has `api-bridge` and its env has this
  run dir); `[]` otherwise.
  """
  def pid_bridge(run) do
    with {:ok, txt} <- File.read(paths(run).pid),
         [pid | rest] <- String.split(String.trim(txt)),
         {:ok, st} <- start_time(pid),
         true <- rest in [[st], []],
         true <- bridge_proc?(pid, run) do
      [{pid, st}]
    else
      _ -> []
    end
  end

  # SIGTERM the verified pid-file bridge, wait up to term_ms, then SIGKILL
  defp stop_pid_bridge(run, opts) do
    want = "JCODE_RUNTIME_DIR=" <> run
    term_kill(pid_bridge(run), &(want in &1), opts[:term_ms] || 3000)
  end

  @doc false
  def term_kill(stamped, env_ok, term_ms) do
    live = kill_verified(stamped, "TERM", env_ok)
    deadline = now() + term_ms
    wait_gone(stamped, deadline)
    kill_verified(stamped, "KILL", env_ok)
    live
  end

  defp wait_gone(stamped, deadline) do
    alive = for {p, st} <- stamped, start_time(p) == {:ok, st}, do: p
    if alive != [] and now() < deadline, do: (Process.sleep(50); wait_gone(stamped, deadline))
  end

  @doc "True when the recorded bridge pid still runs and is the same process (start time matches)."
  def bridge_running?(run) do
    with {:ok, txt} <- File.read(paths(run).pid),
         [pid | rest] <- String.split(String.trim(txt)),
         {:ok, st} <- start_time(pid) do
      # a bare pid (start time not yet recorded) only counts when that
      # process is a bridge of this run dir, not some reused pid
      rest == [st] or (rest == [] and bridge_proc?(pid, run))
    else
      _ -> false
    end
  end

  defp bridge_proc?(pid, run) do
    with {:ok, cmd} <- File.read("/proc/#{pid}/cmdline"),
         {:ok, env} <- File.read("/proc/#{pid}/environ") do
      "api-bridge" in String.split(cmd, <<0>>) and ("JCODE_RUNTIME_DIR=" <> run) in String.split(env, <<0>>)
    else
      _ -> false
    end
  end

  @doc """
  Identity of the daemon that serves `run` ("<bridge pid>-<start time>"), or nil. jcode numbers
  custom tool calls per daemon ("sdk-1", "sdk-2", ...), so a call id alone repeats after a daemon
  restart; prefixing it with this identity keeps idempotency keys unique.
  """
  def epoch(nil), do: nil
  def epoch(run) do
    with {:ok, txt} <- File.read(paths(run).pid),
         [pid | rest] <- String.split(String.trim(txt)),
         {:ok, st} <- (case rest do [st | _] -> {:ok, st}; [] -> start_time(pid) end) do
      pid <> "-" <> st
    else
      _ -> nil
    end
  end

  def start_time(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, after_comm] <- :binary.split(stat, ")", [:trim]) |> rsplit(stat),
         st when is_binary(st) <- after_comm |> String.split() |> Enum.at(19) do
      {:ok, st}
    else
      _ -> :error
    end
  end

  # the command name may itself contain ")": split at the last one
  defp rsplit(_, stat) do
    case :binary.matches(stat, ")") do
      [] -> :error
      ms -> {pos, 1} = List.last(ms); [binary_part(stat, 0, pos), binary_part(stat, pos + 1, byte_size(stat) - pos - 1)]
    end
  end

  @doc """
  Pids listening on the unix socket path `sock` (from `<proc>/net/unix`, then
  `<proc>/*/fd` links `socket:[inode]`). `opts[:proc]` overrides the /proc root.
  """
  def listeners(sock, opts \\ []) do
    proc = opts[:proc] || "/proc"
    case listen_inodes(sock, proc) do
      [] -> []
      inodes -> socket_pids(MapSet.new(inodes), proc)
    end
  end

  @doc false
  def listen_inodes(sock, proc \\ "/proc") do
    case File.read(Path.join(proc, "net/unix")) do
      {:ok, txt} ->
        for line <- tl(String.split(txt, "\n")), [_num, _ref, _proto, flags, _type, "01", inode, path] <-
              [String.split(line, " ", trim: true, parts: 8) |> Enum.map(&String.trim/1)],
            path == sock, listening_flags?(flags), do: inode
      _ -> []
    end
  end

  defp listening_flags?(flags) do
    case Integer.parse(flags, 16) do
      {f, ""} -> Bitwise.band(f, 0x10000) != 0
      _ -> false
    end
  end

  defp socket_pids(inodes, proc, pids \\ nil) do
    links = MapSet.new(inodes, &"socket:[#{&1}]")
    for pid <- pids || (case File.ls(proc) do {:ok, l} -> l; _ -> [] end), String.match?(pid, ~r/^\d+$/),
        {:ok, fds} <- [Fs.ls(Path.join([proc, pid, "fd"]))],
        Enum.any?(fds, fn fd -> case File.read_link(Path.join([proc, pid, "fd", fd])) do
          {:ok, l} -> MapSet.member?(links, l)
          _ -> false
        end end), do: pid
  end

  @doc "True when a pid outside our daemon's processes listens on the main socket (cheap: no /proc-wide scan in the normal case)."
  def ghost?(run, opts \\ []), do: unowned_listeners(run, opts) != []

  # Listener pids on `run`'s main socket that are not ours. The normal case (the
  # listener is the daemon we launched, or a descendant of it) costs a few reads of
  # the pid-file process subtree; only an inode nobody in that subtree holds sends
  # us to the /proc-wide fd scan plus environ scan (hundreds of ms to tens of
  # seconds on a busy host, which used to sit on every spawn's connect path).
  defp unowned_listeners(run, opts) do
    proc = opts[:proc] || "/proc"
    case listen_inodes(paths(run).main, proc) do
      [] -> []
      inodes ->
        tree = own_tree(run, proc)
        if tree != [] and covered?(inodes, tree, proc) do
          []
        else
          socket_pids(MapSet.new(inodes), proc) -- procs(run)
        end
    end
  end

  # pids of the pid-file process and everything below it (no scan: /proc/<pid>/task/*/children)
  defp own_tree(run, proc) do
    with {:ok, txt} <- File.read(paths(run).pid),
         [pid | _] <- String.split(txt),
         true <- File.exists?(Path.join(proc, pid)) do
      [pid | descendants(pid, proc, 0)]
    else
      _ -> []
    end
  end

  defp descendants(_pid, _proc, depth) when depth > 6, do: []
  defp descendants(pid, proc, depth) do
    tasks = case Fs.ls(Path.join([proc, pid, "task"])) do {:ok, l} -> l; _ -> [] end
    kids = for t <- tasks, {:ok, txt} <- [Fs.read(Path.join([proc, pid, "task", t, "children"]))], k <- String.split(txt), do: k
    kids = Enum.uniq(kids)
    kids ++ Enum.flat_map(kids, &descendants(&1, proc, depth + 1))
  end

  # every listening inode is held by a process of our tree
  defp covered?(inodes, tree, proc) do
    held = for pid <- tree, {:ok, fds} <- [Fs.ls(Path.join([proc, pid, "fd"]))],
               fd <- fds, {:ok, "socket:[" <> rest} <- [Fs.read_link(Path.join([proc, pid, "fd", fd]))],
               do: String.trim_trailing(rest, "]")
    Enum.all?(inodes, &(&1 in held))
  end

  @doc """
  Kills processes listening on `run`'s main socket that are not ours (no
  JCODE_RUNTIME_DIR=run), e.g. a server a TUI spawned while our daemon was down.
  SIGTERM, then SIGKILL after `opts[:term_ms]` (2 s). If a ghost held the path and
  the main socket now refuses while our processes live, ours lost the path: they
  are killed so the normal reconnect relaunches. Returns the killed pids.
  """
  def kill_ghosts(run, opts \\ []) do
    main = paths(run).main
    case unowned_listeners(run, opts) do
      [] -> []
      ghosts ->
        ours = procs(run)
        want = "JCODE_RUNTIME_DIR=" <> run
        killed = term_kill(stamp(ghosts -- ours), &(want not in &1), opts[:term_ms] || 2000)
        lost = ours != [] and main_state(main) == :down
        Logger.warning("daemon #{run}: killed ghost listeners #{inspect(killed)} on #{main}" <> if(lost, do: "; our server lost the path, killing it", else: ""))
        if lost, do: kill_procs(run, "KILL")
        killed
    end
  end

  def launch(opts) do
    t0 = now()
    run = opts[:run]
    p = paths(run)
    File.mkdir_p!(run)
    fresh = fresh_run?(p)
    kill_ghosts(run, opts)
    t1 = now()
    # Only the bridge may be gone while its server still serves the main
    # socket: then stop just the old bridge processes and let the new bridge
    # attach to the live server. Otherwise a leftover server would hold the
    # main socket's lock while we delete its file: stop every process.
    # The main socket decides: a server that accepts (or is merely slow, i.e.
    # not provably gone) is kept and only the verified pid-file bridge goes.
    # Only a refused or missing main socket means no server serves this run:
    # then its leftover processes get SIGTERM, then SIGKILL. A run dir that has
    # never held a daemon (no pid, socket or bin file) has nothing to stop, so the
    # /proc-wide environ scan is skipped: it cost seconds per spawn on a busy host.
    want = "JCODE_RUNTIME_DIR=" <> run
    cond do
      fresh -> :ok
      main_state(p.main) != :down ->
        term_kill(pid_bridge(run), &(want in &1), opts[:term_ms] || 3000)
        for f <- [p.api, p.pid, p.bin], do: File.rm(f)
      true ->
        term_kill(procs(run) |> stamp(), &(want in &1), opts[:term_ms] || 3000)
        for f <- [p.api, p.main, p.pid, p.bin], do: File.rm(f)
    end
    t2 = now()
    bin = opts[:jcode_bin] || Polianka.Actions.Runner.resolve("jcode", "/", [{"PATH", Polianka.Actions.Runner.child_path()}])
    id = bin_id(bin)
    seed_tool_homes(run, System.get_env(), :async)
    t3 = now()
    env = launch_env(opts, run, p)
    envs = Enum.map_join(env, " ", fn {k, v} -> "#{k}=#{shq(v)}" end)
    unset = Enum.map_join(Enum.uniq(inherited_jcode_vars(env) ++ node_vars(env) ++ ~w(RELEASE_COOKIE SECRET_KEY_BASE POLIANKA_EDGE_TOKEN)), "", &" -u #{&1}")
    cmd = launch_cmd(Keyword.put(opts, :cgroup, cgroup_for(run)), bin, p, envs, unset)
    # the boot (spawn until the socket answers) holds one slot of the launch gate
    booted =
      LaunchGate.run(fn ->
        tg = now()

        case System.cmd("sh", ["-c", cmd], stderr_to_stdout: true) do
          {_, 0} ->
            t4 = now()
            {:ok, tg, t4, launched(run, p, id)}

          {out, code} ->
            {:failed, out, code}
        end
      end)

    case booted do
      {:ok, tg, t4, res} ->
        t5 = now()
        log_steps(run, t5 - t0, ghosts_pre: t1 - t0, stop_old: t2 - t1, seed_homes: t3 - t2, gate_wait: tg - t3, spawn: t4 - tg, wait_ready_and_post: t5 - t4)
        self_test(res, opts)

      {:failed, out, code} ->
        Logger.error("daemon launch #{run} failed (#{code}): #{String.slice(out, 0, 500)}")
        {:error, {:launch_failed, code}}
    end
  end

  # nothing of an earlier daemon is left in this run dir
  defp fresh_run?(p), do: not Enum.any?([p.pid, p.main, p.api, p.bin], &Fs.exists?/1)

  # one line per launch with the ms of each step; a warning when slow, so a slow
  # connect names its step in the journal
  defp log_steps(run, total, steps) do
    line = "daemon launch #{run}: #{total} ms (" <> Enum.map_join(steps, ", ", fn {k, v} -> "#{k} #{v}" end) <> ")"
    if total > 2000, do: Logger.warning(line), else: Logger.info(line)
  end

  # Rule 6: probe the sandbox the daemon just started in (async, off the launch path); a failure
  # is a hub bug and goes to the manager, never to the session as an access request
  defp self_test({:ok, _} = res, opts) do
    sb = opts[:sandbox]

    if (is_map(sb) or (is_list(sb) and sb != [])) and (if is_nil(opts[:selftest]), do: Polianka.Config.get(:sandbox_selftest), else: opts[:selftest]) do
      Task.start(fn -> Polianka.Sandbox.SelfTest.run_and_report(Map.new(sb), opts[:sandbox_fs]) end)
    end

    res
  end

  defp self_test(res, _opts), do: res

  defp launched(run, p, id) do
    if id, do: Polianka.EventStore.Fsync.write_atomic(p.bin, id <> "\n")
    res = wait(run, System.monotonic_time(:millisecond) + 30_000, p.pid)
    with {:ok, _} <- res, {:ok, txt} <- File.read(p.pid), [pid] <- String.split(String.trim(txt)),
         {:ok, st} <- start_time(pid) do
      Polianka.EventStore.Fsync.write_atomic(p.pid, "#{pid} #{st}\n")
    end
    with {:ok, _} <- res, do: kill_ghosts(run)
    res
  end

  @doc """
  The shell command that starts the daemon detached. With `opts[:sandbox]`
  (the `Polianka.Sandbox.build/2` input minus `:argv`) the exec'd command is
  the bwrap argv around jcode: its mkdir list is created first and the spec
  summary is written to `<run>/sandbox.json`. Either way the pid file holds the
  exec'd process (bwrap or jcode), whose exit means the daemon is gone.
  With `opts[:cgroup]` (see `cgroup_target/3`) the shell first moves itself into
  that cgroup, so the exec'd process and all it starts stay there.
  """
  def launch_cmd(opts, bin, p, envs, unset) do
    run = opts[:run]
    jcode = [bin, "--no-update", "api-bridge", "--api-socket", p.api]
    inner =
      case opts[:sandbox] do
        sb when is_map(sb) or (is_list(sb) and sb != []) ->
          spec = sandbox_spec(sb, jcode, run, opts[:sandbox_fs])
          Enum.map_join(spec.argv, " ", &shq/1)
        _ -> Enum.map_join(jcode, " ", &shq/1)
      end
    "cd #{shq(opts[:cwd] || run)} && env#{unset} #{envs} setsid -f sh -c #{shq("echo $$ > #{shq(p.pid)}; " <> cgroup_move(opts[:cgroup]) <> "exec " <> inner)} >> #{shq(p.log)} 2>&1 < /dev/null"
  end

  @doc """
  Why the live daemon of `opts[:run]` must not be reused for `opts[:sandbox]`, or nil.
  Compared: the writable binds, read-only overlays, masks and landlock recorded in
  `<run>/sandbox.json` against the spec the session's current access builds now (the
  argv is not compared: a new jcode binary alone is not a sandbox change). Only with
  `opts[:respec]` (the session owns the run dir) and only a daemon recorded for this
  session (or with no record): a shared daemon is never replaced on a child's behalf.
  """
  def stale_sandbox(opts) do
    sb = opts[:sandbox]
    with true <- opts[:respec] == true,
         true <- is_map(sb) or (is_list(sb) and sb != []) do
      inp = sb |> Map.new() |> Map.put(:argv, [])
      want = if opts[:sandbox_fs], do: Polianka.Sandbox.build(inp, opts[:sandbox_fs]), else: Polianka.Sandbox.build(inp)
      case recorded_sandbox(opts[:run]) do
        nil -> "no sandbox.json"
        rec ->
          owner = get_in(rec, ["access", "session"])
          cond do
            is_binary(owner) and is_binary(inp[:session]) and owner != inp[:session] -> nil
            Enum.sort(rec["rw"] || []) != Enum.sort(want.rw) -> "rw #{inspect((want.rw -- (rec["rw"] || [])) ++ ((rec["rw"] || []) -- want.rw))}"
            Enum.sort(rec["ro_overlays"] || []) != Enum.sort(want.ro_overlays) -> "read-only overlays"
            (miss = missing_masks(rec["masked"], want.masked)) != [] -> "masks #{inspect(miss)}"
            (rec["landlock"] == true) != want.landlock -> "landlock"
            true -> nil
          end
      end
    else
      _ -> nil
    end
  rescue
    e -> Logger.warning("daemon ensure #{opts[:run]}: sandbox compare failed: #{Exception.message(e)}"); nil
  end

  defp recorded_sandbox(run) do
    with {:ok, bin} <- File.read(Path.join(run, "sandbox.json")), {:ok, %{} = m} <- JSON.decode(bin), do: m, else: (_ -> nil)
  end

  @doc "Build the sandbox spec for jcode, create its mkdirs and record it in `<run>/sandbox.json`."
  def sandbox_spec(sb, jcode, run, fs \\ nil) do
    inp = sb |> Map.new() |> Map.put(:argv, jcode)
    for d <- inp[:host_rw] || [], do: File.mkdir_p!(d)
    spec = if fs, do: Polianka.Sandbox.build(inp, fs), else: Polianka.Sandbox.build(inp)
    for d <- spec.mkdir, do: File.mkdir_p!(d)
    rec = %{schema: "polianka.daemon_sandbox/1", argv_sha: spec.argv_sha, profile: spec.profile, masked: spec.masked,
            landlock: spec.landlock, rw: spec.rw, ro_overlays: spec.ro_overlays, argv: spec.argv,
            tmp: spec.effective.tmp, access: Polianka.Access.from_spec(spec, inp)}
    Polianka.EventStore.Fsync.write_atomic(Path.join(run, "sandbox.json"), JSON.encode!(rec) <> "\n")
    if is_binary(inp[:session]), do: Polianka.Access.announce(inp[:session], rec.access)
    spec
  end

  @doc """
  The daemon's environment. Everything jcode keeps on disk stays under the
  session's own home: JCODE_STATE_DIR is set explicitly, because an inherited
  one (a node started from inside a jcode session) would point the daemon at
  that session's swarm state, and the daemon then marks the other session's
  workers failed ("No such file or directory") because their files are not in
  its home.
  """
  def launch_env(opts, run, p) do
    [
      # the hub's PATH plus the user's login dirs (cargo, ~/.local/bin, nvm node): a hub started
      # with a minimal PATH must not leave uv or the user's tools missing in the daemon
      {"PATH", opts[:path] || Polianka.Actions.Runner.child_path()},
      {"JCODE_HOME", opts[:home]},
      {"JCODE_STATE_DIR", Path.join(opts[:home], "state")},
      {"JCODE_RUNTIME_DIR", run},
      {"JCODE_API_SOCKET", p.api},
      {"JCODE_SOCKET", p.main},
      {"JCODE_NO_AUTO_UPDATE", "1"},
      {"JCODE_TEST_SESSION", "1"},
      # Background-task completions come back as wake_requested events and the
      # session delivers them itself (it also works across node restarts).
      {"JCODE_WAKE_MODE", "external"},
      # same daemon settings as the TS host: no telemetry, no self-install,
      # the session's own web search tool, swarm workers inherit the model
      {"JCODE_DISABLE_TELEMETRY", "1"},
      {"JCODE_INSTALL_DIR", ""},
      {"JCODE_WEBSEARCH_PREFER_NATIVE", "0"},
      {"JCODE_SWARM_MODEL", "inherit"},
      # ownership marker for the boot sweep: never touch another edge's daemons
      {"POLIANKA_EDGE", opts[:edge] || edge_id()}
    ] ++ tool_home_env(run) ++ if(opts[:cwd], do: [{"GIT_CEILING_DIRECTORIES", git_ceiling(opts[:cwd])}], else: [])
  end

  @doc """
  Per-session tool *state* homes, in the session's private tmp (`<run>/tmp`, the sandbox's
  /tmp, also bound at its own path): MIX_HOME, HEX_HOME, REBAR_CACHE_DIR, npm_config_cache.
  Never inside a worktree (nothing to commit by accident) and never the shared ones (a
  sandboxed session cannot write them). Package caches that are shared on purpose (cargo,
  pip, pixi) are not here. `seed_tool_homes/2` fills them before launch.
  """
  def tool_home_env(run) do
    t = Path.join(run, "tmp")
    [{"MIX_HOME", Path.join(t, "mix")}, {"HEX_HOME", Path.join(t, "hex")},
     {"REBAR_CACHE_DIR", Path.join(t, "rebar3")}, {"npm_config_cache", Path.join(t, ".cache/npm")}]
  end

  @doc """
  Seed the session's tool homes once (missing only): MIX_HOME is a copy of the node's
  (`$MIX_HOME` or ~/.mix: the hex archive and rebar, ~2 MB, `cp -a --reflink=auto`);
  HEX_HOME gets the registry cache copied and every cached package tarball symlinked from
  the node's (`$HEX_HOME` or ~/.hex), so deps resolve without downloads while new ones land
  in the session's own dir. Returns the ms it took.
  """
  def seed_tool_homes(run, sys \\ System.get_env(), mode \\ :sync)

  # mode :async: the whole seeding (a ~2 MB copy and one symlink per cached hex tarball, all on
  # NFS: 0.5-2 s, more when several sessions start at once) runs in a task while the daemon
  # starts. Nothing needs the tool homes before a tool first runs, and the first turn is
  # seconds away, so a spawn never waits on it. The dirs themselves are made here, at once.
  def seed_tool_homes(run, sys, :async) do
    t0 = System.monotonic_time(:millisecond)
    for d <- Map.values(Map.new(tool_home_env(run))), do: Fs.mkdir_p(Path.dirname(d))

    try do
      {:ok, _} = Task.Supervisor.start_child(Polianka.Tasks, fn -> seed_tool_homes(run, sys, :sync) end)
    catch
      :exit, _ -> seed_tool_homes(run, sys, :sync)
    end

    System.monotonic_time(:millisecond) - t0
  end

  def seed_tool_homes(run, sys, _sync) do
    t0 = System.monotonic_time(:millisecond)
    env = Map.new(tool_home_env(run))
    home = System.user_home() || "/"
    mix_src = sys["MIX_HOME"] || Path.join(home, ".mix")
    hex_src = sys["HEX_HOME"] || Path.join(home, ".hex")
    mix = env["MIX_HOME"]
    hex = env["HEX_HOME"]
    for d <- Map.values(env), do: Fs.mkdir_p(Path.dirname(d))
    # copied beside and renamed in, so a tool never sees a half-copied MIX_HOME
    if Fs.dir?(mix_src) and not Fs.exists?(mix) and Path.expand(mix_src) != mix do
      tmp = mix <> ".seeding"
      File.rm_rf(tmp)
      with {_, 0} <- System.cmd("cp", ["-a", "--reflink=auto", mix_src, tmp], stderr_to_stdout: true),
           do: Fs.rename(tmp, mix)
    end
    Fs.mkdir_p(mix)
    Fs.mkdir_p(hex)
    if File.dir?(hex_src) and not File.exists?(Path.join(hex, ".seeded")) and Path.expand(hex_src) != hex,
      do: seed_hex(hex_src, hex)
    System.monotonic_time(:millisecond) - t0
  rescue
    e ->
      Logger.warning("seed_tool_homes #{run}: #{Exception.message(e)}")
      0
  end

  defp seed_hex(hex_src, hex) do
    t0 = System.monotonic_time(:millisecond)
    for f <- ["cache.ets"], File.regular?(Path.join(hex_src, f)), do: File.cp(Path.join(hex_src, f), Path.join(hex, f))
    for repo <- ls(Path.join(hex_src, "packages")), src = Path.join([hex_src, "packages", repo]), File.dir?(src) do
      dst = Path.join([hex, "packages", repo])
      File.mkdir_p(dst)
      for f <- ls(src), not File.exists?(Path.join(dst, f)), do: File.ln_s(Path.join(src, f), Path.join(dst, f))
    end
    File.write(Path.join(hex, ".seeded"), hex_src)
    ms = System.monotonic_time(:millisecond) - t0
    if ms > 500, do: Logger.info("seed_tool_homes #{hex}: hex links took #{ms} ms")
    :ok
  rescue
    e -> Logger.warning("seed_tool_homes #{hex}: #{Exception.message(e)}")
  end

  defp ls(d), do: (case File.ls(d) do {:ok, l} -> Enum.sort(l); _ -> [] end)

  @doc "GIT_CEILING_DIRECTORIES for a root folder: its parent (logical and real), so git never finds a repo above it."
  def git_ceiling(root) do
    root = Path.expand(root)
    real = resolve(root)
    [Path.dirname(root), Path.dirname(real)] |> Enum.uniq() |> Enum.join(":")
  end

  defp resolve(path) do
    case System.cmd("realpath", ["-m", path], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> path
    end
  rescue
    _ -> path
  end

  @doc """
  JCODE_* variables of this node's environment that the daemon must not inherit.
  Provider configuration (JCODE_OPENAI_COMPAT_*: endpoint, default model) is
  not session state and passes through.
  """
  def inherited_jcode_vars(env, sys \\ System.get_env()) do
    set = MapSet.new(env, &elem(&1, 0))
    for {k, _} <- sys, String.starts_with?(k, "JCODE_"), not String.starts_with?(k, "JCODE_OPENAI_COMPAT_"),
        not MapSet.member?(set, k),
        Regex.match?(~r/^[A-Z0-9_]+$/, k), do: k
  end

  @doc """
  The node's own POLIANKA_* and RELEASE_* variables (data dir, ports, release
  paths) that a session daemon must not inherit, unless launch_env sets them.
  """
  def node_vars(env, sys \\ System.get_env()) do
    set = MapSet.new(env, &elem(&1, 0))
    for {k, _} <- sys, String.starts_with?(k, ["POLIANKA_", "RELEASE_"]), not MapSet.member?(set, k),
        Regex.match?(~r/^[A-Z0-9_]+$/, k), do: k
  end

  defp wait(run, deadline, pidfile) do
    cond do
      alive?(run) -> {:ok, :launched}
      System.monotonic_time(:millisecond) > deadline -> {:error, :daemon_start_timeout}
      exited?(pidfile) -> {:error, :daemon_exited}
      true -> Process.sleep(100); wait(run, deadline, pidfile)
    end
  end

  defp exited?(pidfile) do
    case File.read(pidfile) do
      {:ok, txt} -> not File.exists?("/proc/#{txt |> String.split() |> List.first()}")
      _ -> false
    end
  end

  def kill(run, sig \\ "KILL"), do: kill_procs(run, sig)

  # The bridge and the server it starts both carry JCODE_RUNTIME_DIR=run in
  # their environment; the server is not in the bridge's process group.
  def procs(run) do
    want = "JCODE_RUNTIME_DIR=" <> run
    for pid <- File.ls!("/proc"), String.match?(pid, ~r/^\d+$/),
        {:ok, env} <- [File.read("/proc/#{pid}/environ")],
        want in String.split(env, <<0>>), do: pid
  end

  defp main_state(sock) do
    case :gen_tcp.connect({:local, sock}, 0, [:binary, active: false], 1000) do
      {:ok, s} -> :gen_tcp.close(s); :up
      {:error, e} when e in [:enoent, :econnrefused] -> :down
      _ -> :unknown
    end
  end

  @doc "Bridge processes of this run (cmdline has `api-bridge`)."
  def bridge_procs(run) do
    for pid <- procs(run), {:ok, cmd} <- [File.read("/proc/#{pid}/cmdline")],
        "api-bridge" in String.split(cmd, <<0>>), do: pid
  end

  def kill_procs(run, sig) do
    want = "JCODE_RUNTIME_DIR=" <> run
    procs(run) |> stamp() |> kill_verified(sig, &(want in &1))
  end

  # {pid, start time} pairs captured at scan time
  defp stamp(pids), do: for(p <- pids, {:ok, st} <- [start_time(p)], do: {p, st})

  # Re-check identity right before the signal: a pid that exited and was
  # reused between scan and kill has another start time (or env) and is spared.
  @doc false
  def kill_verified(stamped, sig, env_ok) do
    live = for {p, st} <- stamped, start_time(p) == {:ok, st}, env_ok.(environ(p)), do: p
    if live != [], do: System.cmd("kill", ["-#{sig}" | live], stderr_to_stdout: true)
    live
  end

  defp environ(pid) do
    case File.read("/proc/#{pid}/environ") do
      {:ok, env} -> String.split(env, <<0>>)
      _ -> []
    end
  end

  @doc """
  Daemons this edge launched under `root` (a run dir prefix): `[{pid, run, start}]`.
  Only processes carrying both `POLIANKA_EDGE=<edge>` and a
  `JCODE_RUNTIME_DIR` inside `root` qualify, so the shared daemon (no marker,
  run dir elsewhere) and other edges' daemons are never listed.
  """
  def edge_procs(root, edge \\ edge_id()) do
    root = Path.expand(root)
    for pid <- File.ls!("/proc"), String.match?(pid, ~r/^\d+$/),
        env = environ(pid), ("POLIANKA_EDGE=" <> edge) in env,
        run = Enum.find_value(env, fn "JCODE_RUNTIME_DIR=" <> r -> r; _ -> nil end),
        run != nil and inside?(Path.expand(run), root),
        {:ok, st} <- [start_time(pid)], do: {pid, run, st}
  end

  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  @doc """
  Boot sweep: kill this edge's daemons under `root` whose run dir is not in
  `keep` (sessions still live). Identity is re-checked before each kill.
  Returns the killed pids.
  """
  def sweep(root, keep, opts \\ []) do
    edge = opts[:edge] || edge_id()
    keep = MapSet.new(keep, &Path.expand/1)
    victims = for {p, run, st} <- edge_procs(root, edge), not MapSet.member?(keep, Path.expand(run)), do: {p, st}
    killed = kill_verified(victims, opts[:sig] || "KILL", &(("POLIANKA_EDGE=" <> edge) in &1))
    if killed != [], do: Logger.info("daemon sweep: killed #{length(killed)} orphan jcode processes under #{root}")
    killed
  end

  @doc "Reap a finished or killed session's daemon: stop its processes, drop sockets and pid file."
  def reap(run) do
    killed = kill_procs(run, "KILL")
    kill_cgroup(run)
    p = paths(run)
    for f <- [p.api, p.main, p.pid, p.bin], do: File.rm(f)
    killed
  end

  @doc """
  Kills whatever is left in the run's own cgroup leaf (a process that cleared its environment, so the
  JCODE_RUNTIME_DIR match missed it) and removes the leaf. No-op without a leaf. Returns the killed pids.
  """
  def kill_cgroup(run), do: Polianka.Safe.run(:daemon_kill_cgroup, fn -> do_kill_cgroup(run) end, [])

  defp do_kill_cgroup(run) do
    with {:ok, txt} <- File.read("/proc/self/cgroup"), dir when is_binary(dir) <- cgroup_target(run, txt), true <- File.dir?(dir) do
      pids = case File.read(Path.join(dir, "cgroup.procs")) do
        {:ok, b} -> String.split(b)
        _ -> []
      end

      # cgroup.kill (kernel 5.14+) takes the whole subtree at once; older kernels get a signal per pid
      if File.write(Path.join(dir, "cgroup.kill"), "1") != :ok and pids != [], do: System.cmd("kill", ["-KILL" | pids], stderr_to_stdout: true)
      File.rmdir(dir)
      pids
    else
      _ -> []
    end
  end

  @doc """
  Masks the wanted sandbox has that the running one lacks. A release path is compared without
  its version (`releases/<ver>/` → `releases/*/`, every deploy changes it) and per-user runtime
  sockets (`/run/user/<uid>/…`, they come and go) are ignored; an extra mask in the running
  sandbox is safe, so only missing ones make it stale.
  """
  def missing_masks(rec, want) do
    have = MapSet.new(norm_masks(rec || []))
    norm_masks(want || []) |> Enum.reject(&MapSet.member?(have, &1)) |> Enum.uniq()
  end

  defp norm_masks(l) do
    for m <- l, is_binary(m), not String.starts_with?(m, "/run/user/"),
        do: String.replace(m, ~r{/releases/[^/]+/}, "/releases/*/")
  end

  @infra ~w(api-bridge serve bwrap polianka-exec socat polianka-egress)
  @doc "Processes of this run other than the daemon itself and its sandbox plumbing: kernels, background jobs, servers."
  def child_procs(run) do
    bridge = case File.read(paths(run).pid) do
      {:ok, b} -> b |> String.split() |> List.first()
      _ -> nil
    end
    for pid <- procs(run), pid != bridge, {:ok, cmd} <- [File.read("/proc/#{pid}/cmdline")],
        args = String.split(cmd, <<0>>, trim: true), args != [],
        not Enum.any?(args, &(Path.basename(&1) in @infra)), do: {pid, Enum.join(Enum.take(args, 3), " ") |> String.slice(0, 80)}
  rescue
    _ -> []
  end

  @doc "Before an unavoidable relaunch: remember what the session will lose, for a one-line notice after it reconnects."
  def note_lost(run, why) do
    case child_procs(run) do
      [] -> :ok
      kids ->
        details = for {pid, _} <- kids, d = proc_detail(pid), do: d
        body = JSON.encode!(%{"why" => why, "procs" => Enum.map(kids, &elem(&1, 1)), "details" => details, "at" => System.system_time(:millisecond)})
        File.write(Path.join(run, "relaunch-note.json"), body)
    end
  rescue
    _ -> :ok
  end

  # One process the reap will end: its command, when it started, the tail of its output (when stdout is a file).
  defp proc_detail(pid), do: Polianka.Safe.run(:daemon_proc_detail, fn -> do_proc_detail(pid) end, nil)

  defp do_proc_detail(pid) do
    cmd = case File.read("/proc/#{pid}/cmdline") do
      {:ok, c} -> c |> String.split(<<0>>, trim: true) |> Enum.join(" ") |> String.slice(0, 300)
      _ -> nil
    end

    if cmd do
      %{"cmd" => cmd, "started" => started_at(pid), "tail" => out_tail(pid)}
    end
  end

  defp started_at(pid) do
    with {:ok, ticks} <- start_time(pid),
         {t, _} <- Integer.parse(ticks),
         {:ok, stat} <- File.read("/proc/stat"),
         [_, b] <- Regex.run(~r/^btime (\d+)/m, stat) do
      (String.to_integer(b) + div(t, 100)) |> DateTime.from_unix!() |> DateTime.to_iso8601()
    else
      _ -> nil
    end
  end

  defp out_tail(pid), do: Polianka.Safe.run(:daemon_out_tail, fn -> do_out_tail(pid) end, nil)

  defp do_out_tail(pid) do
    with {:ok, f} <- File.read_link("/proc/#{pid}/fd/1"), true <- String.starts_with?(f, "/"), {:ok, %{type: :regular, size: size}} <- File.stat(f),
         {:ok, io} <- File.open(f, [:read, :binary]) do
      try do
        {:ok, _} = :file.position(io, max(size - 400, 0))
        case IO.binread(io, 400) do
          b when is_binary(b) -> b |> String.replace(~r/[^\x09\x0a\x20-\x7e]/u, "") |> String.trim() |> String.slice(-300, 300)
          _ -> nil
        end
      after
        File.close(io)
      end
    else
      _ -> nil
    end
  end

  @doc "The relaunch note left by `note_lost/2`, removed once read; nil when none."
  def take_lost_note(run) do
    f = Path.join(run, "relaunch-note.json")
    with {:ok, b} <- Fs.read(f), _ <- File.rm(f), {:ok, %{} = m} <- JSON.decode(b), do: m, else: (_ -> nil)
  end

  @doc "The one-line notice for a session whose kernels and background processes died in a relaunch."
  def lost_text(%{"why" => cause, "details" => [_ | _] = ds}) do
    lines =
      for d <- Enum.take(ds, 6) do
        "- `#{d["cmd"]}`" <> if(d["started"], do: " (started #{d["started"]})", else: "") <>
          if(d["tail"] not in [nil, ""], do: "; last output: #{inspect(d["tail"])}", else: "")
      end

    "[polianka] Your sandbox was relaunched because #{cause}. These processes were ended and are not restarted; " <>
      "restart what you still need:\n" <> Enum.join(lines, "\n") <> if(length(ds) > 6, do: "\n- and #{length(ds) - 6} more", else: "")
  end

  def lost_text(%{"why" => why, "procs" => procs}) do
    "[polianka] Your sandbox was relaunched because #{why}; your ipython kernel and background processes " <>
      "from before are gone (#{Enum.join(Enum.take(procs, 4), "; ")}#{if length(procs) > 4, do: "; …"}). Restart what you still need."
  end

  def lost_text(_), do: nil

  @doc """
  The leaf cgroup a daemon of `run` moves into, or nil. Derived from the node's
  own cgroup path (`proc_cgroup`, the text of `/proc/self/cgroup`): the leaf is
  `<root>/<user@<uid>.service>/polianka-jcode/jcode-<hash of run>`, a sibling of
  the node's unit under the user manager. The uid comes from that path, never a
  constant. nil when there is no user manager (cgroup v1, a system unit) or the
  user manager directory is not there.
  """
  def cgroup_target(run, proc_cgroup, root \\ "/sys/fs/cgroup") do
    with {:ok, rel} <- user_manager_cgroup(proc_cgroup),
         true <- File.dir?(Path.join(root, rel)) do
      leaf = "jcode-" <> (:crypto.hash(:sha256, run) |> Base.encode16(case: :lower) |> binary_part(0, 16))
      Path.join([root, rel, "polianka-jcode", leaf])
    else
      _ -> nil
    end
  end

  @doc false
  def user_manager_cgroup(proc_cgroup) do
    with "0::" <> path <- Enum.find(String.split(proc_cgroup, "\n"), &String.starts_with?(&1, "0::")),
         segs = String.split(path, "/", trim: true),
         i when is_integer(i) <- Enum.find_index(segs, &Regex.match?(~r/^user@\d+\.service$/, &1)) do
      {:ok, Enum.join(Enum.take(segs, i + 1), "/")}
    else
      _ -> :error
    end
  end

  # The leaf for this run, read from the node's own cgroup. Logs once per
  # launch when there is none (a node outside a user manager keeps the old
  # behaviour: the daemon stays in the node's cgroup).
  defp cgroup_for(run) do
    case File.read("/proc/self/cgroup") do
      {:ok, txt} ->
        case cgroup_target(run, txt) do
          nil ->
            Logger.warning("daemon #{run}: no user-manager cgroup for this node; the daemon stays in the node's cgroup")
            nil

          target ->
            target
        end

      _ ->
        nil
    end
  end

  # Moves the launching shell (its pid is the daemon's) into the leaf before the
  # exec, so jcode, bwrap and everything they start stay in it. A refused move
  # leaves the shell where it is and writes a line to the daemon log.
  defp cgroup_move(nil), do: ""

  defp cgroup_move(target) do
    msg = "polianka: daemon stays in the node's cgroup, cannot move into #{target}"
    "if mkdir -p #{shq(target)} 2>/dev/null && echo $$ > #{shq(Path.join(target, "cgroup.procs"))}; " <>
      "then :; else rmdir #{shq(target)} 2>/dev/null; echo #{shq(msg)} >&2; fi; "
  end

  defp shq(s), do: "'" <> String.replace(to_string(s), "'", "'\\''") <> "'"
end
