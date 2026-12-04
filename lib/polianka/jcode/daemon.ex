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
  alias Polianka.Actions.Runner
  alias Polianka.Fs
  alias Polianka.Jcode.LaunchGate
  alias Polianka.Jcode.Daemon.{Bridge, Lost, Procs, ToolHomes}
  alias Polianka.Sandbox.AdminOverlays

  @doc "This edge's marker, set as POLIANKA_EDGE on every daemon it launches."
  def edge_id do
    Polianka.Config.get(:test_edge_id) ||
      (Polianka.Config.get(:edge_link) || [])[:edge] ||
      (Polianka.Config.get(:edge_runtime) || [])[:edge] ||
      to_string(node())
  end

  def paths(run),
    do: %{
      api: Path.join(run, "jcode-api.sock"),
      main: Path.join(run, "jcode.sock"),
      pid: Path.join(run, "bridge.pid"),
      log: Path.join(run, "bridge.log"),
      bin: Path.join(run, "bridge.bin")
    }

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
      {:ok, s} ->
        :gen_tcp.close(s)
        :up

      {:error, e} when e in [:enoent, :econnrefused] ->
        :down

      {:error, _} ->
        :unknown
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
    if opts[:launch] == false, do: ensure_no_launch(opts), else: ensure_launching(opts)
  end

  # B1: `launch: false` (strict_no_autostart with no TUI attached) reuses a live daemon and never starts or
  # replaces one: a daemon that is provably gone is `{:error, :daemon_down}` (the session becomes `lost`), a
  # slow one `{:error, :daemon_unresponsive}`. No lock, no lease file, nothing is killed.
  defp ensure_no_launch(opts) do
    run = opts[:run]

    case (opts[:probe_fun] || (&probe/2)).(run, opts[:probe_ms] || 1000) |> server_gone(run, opts) do
      :up -> {:ok, :reused}
      :down -> {:error, :daemon_down}
      :unknown -> {:error, :daemon_unresponsive}
    end
  end

  defp ensure_launching(opts) do
    run = opts[:run]
    retries = opts[:lock_retries] || 60

    try do
      case :global.trans(
             {{__MODULE__, run}, self()},
             fn -> with_lease(opts, fn -> ensure_locked(opts) end) end,
             [node()],
             retries
           ) do
        :aborted -> {:error, :locked}
        res -> res
      end
    rescue
      e ->
        Logger.error("daemon ensure #{run}: #{Exception.message(e)}")
        {:error, {:ensure_failed, Exception.message(e)}}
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

    ttl = opts[:lease_ms] || 120_000

    case acquire_lease(run, ttl, deadline) do
      {:ok, mine} ->
        # the launch may wait for a slot of the launch gate longer than the ttl: renew while it runs
        {:ok, beat} = Task.Supervisor.start_child(Polianka.Tasks, fn -> lease_beat(run, mine, ttl) end)

        try do
          fun.()
        after
          send(beat, :stop)
          release_lease(run)
        end

      :timeout ->
        {:error, :locked}
    end
  end

  defp acquire_lease(run, ttl, deadline) do
    me = System.pid()
    {:ok, my_st} = Bridge.start_time(me)
    mine = "#{me} #{my_st}"

    cond do
      not lease_held?(run, ttl, mine) ->
        write_lease(run, mine)
        # two callers can both find the lease free: the later write wins, and the other one yields
        receive do
        after
          10 -> :ok
        end

        if lease_held?(run, ttl, mine), do: acquire_lease(run, ttl, deadline), else: {:ok, mine}

      now() > deadline ->
        :timeout

      true ->
        Process.sleep(100)
        acquire_lease(run, ttl, deadline)
    end
  end

  # another live process holds a fresh lease
  defp lease_held?(run, ttl, mine) do
    case File.read(lease_path(run)) do
      {:ok, txt} ->
        case String.split(String.trim(txt)) do
          [pid, st, at] -> "#{pid} #{st}" != mine and lease_fresh?(at, ttl) and Bridge.start_time(pid) == {:ok, st}
          _ -> false
        end

      _ ->
        false
    end
  end

  defp lease_fresh?(at, ttl) do
    case Integer.parse(at) do
      {t, ""} -> System.os_time(:millisecond) - t < ttl
      _ -> false
    end
  end

  defp lease_beat(run, mine, ttl) do
    receive do
      :stop ->
        :ok
    after
      max(div(ttl, 3), 50) ->
        if lease_mine?(run, mine), do: write_lease(run, mine)
        lease_beat(run, mine, ttl)
    end
  end

  defp lease_mine?(run, mine) do
    case File.read(lease_path(run)) do
      {:ok, txt} -> String.starts_with?(txt, mine <> " ")
      _ -> false
    end
  end

  defp write_lease(run, mine) do
    case Polianka.Persist.put_bytes(:run_file, lease_path(run), "#{mine} #{System.os_time(:millisecond)}\n") do
      :ok ->
        :ok

      {:error, e} ->
        Logger.warning("daemon lease #{run}: #{inspect(e)}")
        :ok
    end
  end

  defp release_lease(run) do
    me = System.pid()

    case File.read(lease_path(run)) do
      {:ok, txt} -> if hd(String.split(txt, " ", parts: 2)) == me, do: File.rm(lease_path(run))
      _ -> :ok
    end
  end

  def now, do: System.monotonic_time(:millisecond)

  defp ensure_locked(opts), do: probe_once(opts, activity(opts[:run]))

  # H6: one socket probe (is a daemon there at all) and, with `ping: true`, one ready + ping with a deadline
  # (`ping_ms`) for "is it answering". No retry loop: an unanswered ping on a live bridge whose log and socket
  # did not move during the deadline is the only thing that replaces a daemon.
  defp probe_once(opts, act0) do
    run = opts[:run]

    case (opts[:probe_fun] || (&probe/2)).(run, opts[:probe_ms] || 1000) |> server_gone(run, opts) |> pinged(opts) do
      :up ->
        case stale_sandbox(opts) do
          nil ->
            {:ok, :reused}

          why ->
            # the sandbox is fixed at launch: a live daemon whose spec differs from the session's
            # current access would keep the old binds (a granted path stays read-only)
            Logger.info("daemon ensure #{run}: sandbox spec differs (#{why}); relaunching")
            Lost.note_lost(run, "its sandbox changed (#{why})")
            (opts[:reap_fun] || (&Procs.reap/1)).(run)
            with {:ok, _} <- (opts[:launch_fun] || (&launch/1)).(opts), do: {:ok, :respec}
        end

      :down ->
        launch(opts)

      :unknown ->
        unanswered(opts, act0)
    end
  end

  # the probe (or ping) went unanswered for its whole deadline: replace the bridge only if nothing moved
  defp unanswered(opts, act0) do
    run = opts[:run]

    cond do
      not Bridge.bridge_running?(run) -> launch(opts)
      activity(run) != act0 -> {:error, :daemon_unresponsive}
      Bridge.stop_pid_bridge(run, opts) == [] -> {:error, :daemon_unresponsive}
      true -> launch(opts)
    end
  end

  # A bridge outlives its server (jcode exits after idling with no clients): the API socket
  # still accepts, but every client is closed at once because the main socket refuses.
  # A main socket file nobody listens on is provably gone, so launch: stop_old reaps the
  # orphan bridge. A missing file stays :up while the bridge is young (it may still be starting its server);
  # after `server_grace_ms` (default 30 s) it is gone too: a bridge whose eager server start failed keeps
  # listening with no server behind it and closes every client.
  @server_grace_ms 30_000
  defp server_gone(:up, run, opts) do
    case :gen_tcp.connect({:local, paths(run).main}, 0, [:binary, active: false], 1000) do
      {:ok, s} ->
        :gen_tcp.close(s)
        :up

      {:error, :econnrefused} ->
        Logger.info("daemon ensure #{run}: bridge up but its server is gone; relaunching")
        :down

      {:error, :enoent} ->
        cond do
          bridge_age_ms(run) <= (opts[:server_grace_ms] || @server_grace_ms) ->
            :up

          # a reload removes the socket until the new server binds: its marker is fresh meanwhile
          reloading?(run) ->
            :up

          true ->
            Logger.info("daemon ensure #{run}: bridge up but it never started a server; relaunching")
            :down
        end

      _ ->
        :up
    end
  end

  defp server_gone(other, _run, _opts), do: other

  # how long ago the bridge was launched (its pid file is written at launch); 0 when unknown
  defp bridge_age_ms(run) do
    case File.stat(paths(run).pid, time: :posix) do
      {:ok, st} -> (System.os_time(:second) - st.mtime) * 1000
      _ -> 0
    end
  end

  # the daemon's reload marker (JCODE_RUNTIME_DIR is the run dir) was written in the last minute
  defp reloading?(run) do
    case File.stat(Path.join(run, "jcode.reload"), time: :posix) do
      {:ok, st} -> System.os_time(:second) - st.mtime < 60
      _ -> false
    end
  end

  defp pinged(:up, opts) do
    if opts[:ping] == true, do: Polianka.Jcode.Ping.run(opts[:run], opts[:ping_ms] || 10_000), else: :up
  end

  defp pinged(other, _opts), do: other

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

  def launch(opts) do
    t0 = now()
    run = opts[:run]
    p = paths(run)
    File.mkdir_p!(run)
    fresh = fresh_run?(p)
    Bridge.kill_ghosts(run, opts)
    t1 = now()
    kept = stop_old(run, p, fresh, opts) == :kept_server
    t2 = now()

    bin =
      opts[:jcode_bin] ||
        Runner.resolve("jcode", "/", [{"PATH", Runner.child_path()}])

    # a kept server still runs the binary recorded in the bin file: the new bridge must not
    # claim its id, or the stale-binary swap would never fire for this run
    id = if kept, do: nil, else: bin_id(bin)
    ToolHomes.seed_tool_homes(run, System.get_env(), :async)
    t3 = now()
    # the spawn (not the sandbox spec, built before the slot is taken, and not the wait for the socket) holds one
    # slot of the launch gate. A run
    # that booted before (a live daemon, or a sandbox.json left by one: access and stale-sandbox relaunches
    # stop and reap the old daemon first, so only that file tells them apart) is a relaunch and waits behind
    # every new session; a stopped session that is resumed counts as one too
    kind = if fresh and not Fs.exists?(Path.join(run, "sandbox.json")), do: :start, else: :relaunch
    # a kept server keeps its own link: no new token (nothing would read and delete its file)
    cmd = spawn_cmd(Keyword.put(opts, :host_link, not kept), run, p, bin)
    tspec = now()
    boot(%{run: run, p: p, id: id, kind: kind, cmd: cmd, tspec: tspec}, [t0, t1, t2, t3], opts)
  end

  defp log_launch_steps(run, kind, [t0, t1, t2, t3, tspec, tg, t4, t5]) do
    log_steps("#{run} (#{kind})", t5 - t0,
      ghosts_pre: t1 - t0,
      stop_old: t2 - t1,
      seed_homes: t3 - t2,
      sandbox_spec: tspec - t3,
      gate_wait: tg - tspec,
      spawn: t4 - tg,
      wait_ready_and_post: t5 - t4
    )
  end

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
  defp stop_old(run, p, fresh, opts) do
    want = "JCODE_RUNTIME_DIR=" <> run

    cond do
      fresh ->
        :ok

      Procs.main_state(p.main) != :down ->
        Bridge.term_kill(Bridge.pid_bridge(run), &(want in &1), opts[:term_ms] || 3000)
        for f <- [p.api, p.pid], do: File.rm(f)
        :kept_server

      true ->
        Bridge.term_kill(Procs.procs(run) |> Procs.stamp(), &(want in &1), opts[:term_ms] || 3000)
        for f <- [p.api, p.main, p.pid, p.bin], do: File.rm(f)
        :ok
    end
  end

  defp spawn_cmd(opts, run, p, bin) do
    env = launch_env(opts, run, p)
    envs = Enum.map_join(env, " ", fn {k, v} -> "#{k}=#{Procs.shq(v)}" end)

    unset =
      Enum.map_join(
        Enum.uniq(
          ToolHomes.inherited_jcode_vars(env) ++
            ToolHomes.node_vars(env) ++ ~w(RELEASE_COOKIE SECRET_KEY_BASE POLIANKA_EDGE_TOKEN)
        ),
        "",
        &" -u #{&1}"
      )

    launch_cmd(Keyword.put(opts, :cgroup, Procs.cgroup_for(run)), bin, p, envs, unset)
  end

  # the slot is held for the spawn only (`setsid -f` returns once the process is started); the wait for its
  # socket runs after the slot is released. `ts` are the launch's first step times.
  defp boot(%{run: run, p: p, id: id, kind: kind, cmd: cmd, tspec: tspec}, ts, opts) do
    {_waited, spawned} =
      LaunchGate.run_timed(
        fn ->
          tg = now()

          case System.cmd("sh", ["-c", cmd], stderr_to_stdout: true, env: []) do
            {_, 0} -> {:spawned, tg, now()}
            {out, code} -> {:failed, out, code}
          end
        end,
        opts[:launch_gate] || LaunchGate,
        kind,
        opts[:gate_timeout_ms]
      )

    case spawned do
      {:spawned, tg, t4} ->
        res = launched(run, p, id)
        # the bridge starts the server (and its supervisor, which reads and deletes the token file)
        # before it listens; a file still there now was never read (a jcode that ignores the
        # supervisor): remove it so the run's tasks cannot read the token
        File.rm(Polianka.Host.token_file(run))
        log_launch_steps(run, kind, ts ++ [tspec, tg, t4, now()])
        self_test(res, opts)

      {:error, :gate_busy} ->
        File.rm(Polianka.Host.token_file(run))
        Logger.error("daemon launch #{run} (#{kind}): no launch slot free in time")
        {:error, :launch_busy}

      {:failed, out, code} ->
        File.rm(Polianka.Host.token_file(run))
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

    if (is_map(sb) or (is_list(sb) and sb != [])) and
         if(is_nil(opts[:selftest]), do: Polianka.Config.get(:sandbox_selftest), else: opts[:selftest]) do
      Task.start(fn -> Polianka.Sandbox.SelfTest.run_and_report(Map.new(sb), opts[:sandbox_fs]) end)
    end

    res
  end

  defp self_test(res, _opts), do: res

  defp launched(run, p, id) do
    if id, do: Polianka.Persist.put_bytes(:run_file, p.bin, id <> "\n")
    res = Procs.wait(run, System.monotonic_time(:millisecond) + 30_000, p.pid)

    with {:ok, _} <- res,
         {:ok, txt} <- File.read(p.pid),
         [pid] <- String.split(String.trim(txt)),
         {:ok, st} <- Bridge.start_time(pid) do
      Polianka.Persist.put_bytes(:run_file, p.pid, "#{pid} #{st}\n")
    end

    with {:ok, _} <- res, do: Bridge.kill_ghosts(run)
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
          spec = sandbox_spec(host_sandbox(sb), jcode, run, opts[:sandbox_fs])
          Enum.map_join(spec.argv, " ", &Procs.shq/1)

        _ ->
          Enum.map_join(jcode, " ", &Procs.shq/1)
      end

    script = "echo $$ > #{Procs.shq(p.pid)}; " <> Procs.cgroup_move(opts[:cgroup]) <> "exec " <> inner

    "cd #{Procs.shq(opts[:cwd] || run)} && env#{unset} #{envs} setsid -f #{launch_script(run, script)} >> #{Procs.shq(p.log)} 2>&1 < /dev/null"
  end

  # Linux caps one exec argument at 128 KiB (MAX_ARG_STRLEN): a bwrap argv with
  # hundreds of overlays, quoted twice inside `sh -c '...'`, exceeds it and the
  # exec fails with E2BIG (exit 7, no output). A large script goes to
  # `<run>/launch.sh` instead, so the command line stays small.
  @inline_script_max 16_384
  defp launch_script(run, script) when byte_size(script) <= @inline_script_max or run == nil,
    do: "sh -c " <> Procs.shq(script)

  defp launch_script(run, script) do
    path = Path.join(run, "launch.sh")
    Polianka.Persist.put_bytes!(:run_file, path, script <> "\n")
    "sh " <> Procs.shq(path)
  end

  @doc """
  Why the live daemon of `opts[:run]` must not be reused for `opts[:sandbox]`, or nil.
  Compared: the writable binds, read-only overlays and masks recorded in
  `<run>/sandbox.json` against the spec the session's current access builds now (the
  argv is not compared: a new jcode binary alone is not a sandbox change). Only with
  `opts[:respec]` (the session owns the run dir) and only a daemon recorded for this
  session (or with no record): a shared daemon is never replaced on a child's behalf.
  """
  def stale_sandbox(opts) do
    sb = opts[:sandbox]

    with true <- opts[:respec] == true,
         true <- is_map(sb) or (is_list(sb) and sb != []) do
      inp = sb |> host_sandbox() |> Map.new() |> Map.put(:argv, [])
      want = if opts[:sandbox_fs], do: Polianka.Sandbox.build(inp, opts[:sandbox_fs]), else: Polianka.Sandbox.build(inp)

      case recorded_sandbox(opts[:run]) do
        nil -> "no sandbox.json"
        rec -> sandbox_diff(rec, want, inp)
      end
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("daemon ensure #{opts[:run]}: sandbox compare failed: #{Exception.message(e)}")
      nil
  end

  defp sandbox_diff(rec, want, inp) do
    owner = get_in(rec, ["access", "session"])

    cond do
      is_binary(owner) and is_binary(inp[:session]) and owner != inp[:session] ->
        nil

      Enum.sort(rec["rw"] || []) != Enum.sort(want.rw) ->
        "rw #{inspect((want.rw -- (rec["rw"] || [])) ++ ((rec["rw"] || []) -- want.rw))}"

      ro_changed?(rec["ro_overlays"] || [], want) ->
        "read-only overlays"

      (miss = Procs.missing_masks(rec["masked"], want.masked)) != [] ->
        "masks #{inspect(miss)}"

      true ->
        nil
    end
  end

  # The tree pointers among the overlays are a snapshot of the topic's trees at launch (trees made since are
  # checked by Trees.verify_admin!), so a tree made, claimed or removed is no sandbox change. Before this every
  # spare tree the pool made judged each writing session of the topic stale, and the relaunch found the next one.
  defp ro_changed?(rec_ro, want) do
    admin = AdminOverlays.why()
    pointers = for %{path: p, why: ^admin} <- get_in(want, [:effective, :readonly]) || [], into: MapSet.new(), do: p
    rec_set = MapSet.new(rec_ro)
    added = for p <- want.ro_overlays, p not in rec_set, p not in pointers, do: p
    gone = for p <- MapSet.difference(rec_set, MapSet.new(want.ro_overlays)), not gone_pointer?(p), do: p
    added != [] or gone != []
  end

  defp gone_pointer?(p), do: AdminOverlays.pointer?(p) or not Fs.exists?(p)

  defp recorded_sandbox(run) do
    with {:ok, bin} <- File.read(Path.join(run, "sandbox.json")),
         {:ok, %{} = m} <- JSON.decode(bin),
         do: m,
         else: (_ -> nil)
  end

  @doc "Build the sandbox spec for jcode, create its mkdirs and record it in `<run>/sandbox.json`."
  def sandbox_spec(sb, jcode, run, fs \\ nil) do
    inp = sb |> Map.new() |> Map.put(:argv, jcode)
    for d <- inp[:host_rw] || [], do: File.mkdir_p!(d)
    ToolHomes.ensure_private_cookie(inp[:private_cookie])
    spec = if fs, do: Polianka.Sandbox.build(inp, fs), else: Polianka.Sandbox.build(inp)
    for d <- spec.mkdir, do: File.mkdir_p!(d)
    for d <- spec.mkdir, Path.basename(d) == "xdg-runtime", do: File.chmod!(d, 0o700)

    rec = %{
      schema: "polianka.daemon_sandbox/1",
      argv_sha: spec.argv_sha,
      profile: spec.profile,
      masked: spec.masked,
      landlock: spec.landlock,
      rw: spec.rw,
      ro_overlays: spec.ro_overlays,
      argv: spec.argv,
      tmp: spec.effective.tmp,
      access: Polianka.Access.from_spec(spec, inp)
    }

    Polianka.Persist.put_bytes(:run_file, Path.join(run, "sandbox.json"), JSON.encode!(rec) <> "\n")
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
      {"PATH", session_path(opts)},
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
    ] ++
      ToolHomes.tool_home_env(run) ++
      if(opts[:cwd], do: [{"GIT_CEILING_DIRECTORIES", ToolHomes.git_ceiling(opts[:cwd], opts[:repo])}], else: []) ++
      host_env(opts, run)
  end

  # The host link (step 7a, `config :polianka, :host_link` and `:jcode_supervisor`): jcode starts
  # its Elixir supervisor and that connects back to the hub with the run's token. Off: nothing.
  defp host_env(opts, run) do
    case opts[:host_link] != false && Polianka.Host.launch_link(run, opts[:topic], opts[:id]) do
      {:ok, env, _binds} -> env
      _ -> []
    end
  end

  # With the host link on, the sandbox must see the host socket and the supervisor release: both
  # read-only (a unix socket connects on a read-only mount); a path under the host /tmp is hidden
  # by the private /tmp, so it is bound again (then overlaid read-only). Off: the input is returned untouched.
  defp host_sandbox(sb) do
    case Polianka.Host.link_binds() do
      nil ->
        sb

      %{sock_dir: dir, release: rel} ->
        under_tmp = for d <- [dir, rel], d == "/tmp" or String.starts_with?(d, "/tmp/"), do: d

        sb
        |> Map.new()
        |> Map.update(:host_rw, under_tmp, &Enum.uniq(&1 ++ under_tmp))
        |> Map.update(:extra_ro, Enum.uniq([rel | under_tmp]), &Enum.uniq(&1 ++ [rel | under_tmp]))
    end
  end

  # the repo's pixi env bin goes first, so `mix` and `elixir` resolve in the session's shell
  defp session_path(opts) do
    base = opts[:path] || Runner.child_path()

    case ToolHomes.pixi_bin(opts[:cwd], opts[:repo]) do
      nil -> base
      bin -> Runner.merge_path(bin, base)
    end
  end

  defdelegate pid_bridge(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate term_kill(a, b, c), to: Polianka.Jcode.Daemon.Bridge
  defdelegate bridge_running?(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate start_time(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate listeners(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate listeners(a, b), to: Polianka.Jcode.Daemon.Bridge
  defdelegate listen_inodes(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate listen_inodes(a, b), to: Polianka.Jcode.Daemon.Bridge
  defdelegate ghost?(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate ghost?(a, b), to: Polianka.Jcode.Daemon.Bridge
  defdelegate kill_ghosts(a), to: Polianka.Jcode.Daemon.Bridge
  defdelegate kill_ghosts(a, b), to: Polianka.Jcode.Daemon.Bridge
  defdelegate tool_home_env(a), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate seed_tool_homes(a), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate seed_tool_homes(a, b), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate seed_tool_homes(a, b, c), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate git_ceiling(a), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate git_ceiling(a, b), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate inherited_jcode_vars(a), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate inherited_jcode_vars(a, b), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate node_vars(a), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate node_vars(a, b), to: Polianka.Jcode.Daemon.ToolHomes
  defdelegate kill(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate kill(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate procs(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate bridge_procs(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate kill_procs(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate kill_verified(a, b, c), to: Polianka.Jcode.Daemon.Procs
  defdelegate edge_procs(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate edge_procs(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate sweep(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate sweep(a, b, c), to: Polianka.Jcode.Daemon.Procs
  defdelegate reap(a, reason \\ :user), to: Polianka.Jcode.Daemon.Procs
  defdelegate kill_cgroup(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate missing_masks(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate child_procs(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate child_procs(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate procs_by_run(a), to: Polianka.Jcode.Daemon.Procs
  defdelegate note_lost(a, b), to: Polianka.Jcode.Daemon.Lost
  defdelegate take_lost_note(a), to: Polianka.Jcode.Daemon.Lost
  defdelegate lost_text(a), to: Polianka.Jcode.Daemon.Lost
  defdelegate cgroup_target(a, b), to: Polianka.Jcode.Daemon.Procs
  defdelegate cgroup_target(a, b, c), to: Polianka.Jcode.Daemon.Procs
  defdelegate user_manager_cgroup(a), to: Polianka.Jcode.Daemon.Procs
end
