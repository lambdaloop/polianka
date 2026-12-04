defmodule Polianka.Jcode.Daemon.Procs do
  @moduledoc "Process enumeration, kills, sweeps and cgroup handling for a run's daemon."
  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Jcode.Daemon
  alias Polianka.Jcode.Daemon.Bridge

  def wait(run, deadline, pidfile) do
    cond do
      Daemon.alive?(run) ->
        {:ok, :launched}

      System.monotonic_time(:millisecond) > deadline ->
        {:error, :daemon_start_timeout}

      exited?(pidfile) ->
        {:error, :daemon_exited}

      true ->
        Process.sleep(100)
        wait(run, deadline, pidfile)
    end
  end

  def exited?(pidfile) do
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

    for pid <- File.ls!("/proc"),
        String.match?(pid, ~r/^\d+$/),
        {:ok, env} <- [File.read("/proc/#{pid}/environ")],
        want in String.split(env, <<0>>),
        do: pid
  end

  @doc """
  The processes of every run in `runs` from ONE walk of /proc: `%{run => [pid]}`. `procs/1` walks /proc for a
  single run, which costs seconds on a busy machine, so a caller that asks about many runs (the migration
  preflight) scans once and hands each run its pids to `child_procs/2`.
  """
  def procs_by_run(runs) do
    want = MapSet.new(runs, &("JCODE_RUNTIME_DIR=" <> &1))
    empty = Map.new(runs, &{&1, []})

    for pid <- File.ls!("/proc"),
        String.match?(pid, ~r/^\d+$/),
        {:ok, env} <- [File.read("/proc/#{pid}/environ")],
        hit <- String.split(env, <<0>>),
        MapSet.member?(want, hit),
        reduce: empty do
      acc -> Map.update!(acc, String.replace_prefix(hit, "JCODE_RUNTIME_DIR=", ""), &[pid | &1])
    end
  end

  def main_state(sock) do
    case :gen_tcp.connect({:local, sock}, 0, [:binary, active: false], 1000) do
      {:ok, s} ->
        :gen_tcp.close(s)
        :up

      {:error, e} when e in [:enoent, :econnrefused] ->
        :down

      _ ->
        :unknown
    end
  end

  @doc "Bridge processes of this run (cmdline has `api-bridge`)."
  def bridge_procs(run) do
    for pid <- procs(run),
        {:ok, cmd} <- [File.read("/proc/#{pid}/cmdline")],
        "api-bridge" in String.split(cmd, <<0>>),
        do: pid
  end

  def kill_procs(run, sig) do
    want = "JCODE_RUNTIME_DIR=" <> run
    procs(run) |> stamp() |> kill_verified(sig, &(want in &1))
  end

  # {pid, start time} pairs captured at scan time
  def stamp(pids), do: for(p <- pids, {:ok, st} <- [Bridge.start_time(p)], do: {p, st})

  # Re-check identity right before the signal: a pid that exited and was
  # reused between scan and kill has another start time (or env) and is spared.
  @doc false
  def kill_verified(stamped, sig, env_ok) do
    live = for {p, st} <- stamped, Bridge.start_time(p) == {:ok, st}, env_ok.(environ(p)), do: p
    if live != [], do: System.cmd("kill", ["-#{sig}" | live], stderr_to_stdout: true, env: [])
    live
  end

  def environ(pid) do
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
  def edge_procs(root, edge \\ Daemon.edge_id()) do
    root = Path.expand(root)

    for pid <- File.ls!("/proc"),
        String.match?(pid, ~r/^\d+$/),
        env = environ(pid),
        ("POLIANKA_EDGE=" <> edge) in env,
        run =
          Enum.find_value(env, fn
            "JCODE_RUNTIME_DIR=" <> r -> r
            _ -> nil
          end),
        run != nil and inside?(Path.expand(run), root),
        {:ok, st} <- [Bridge.start_time(pid)],
        do: {pid, run, st}
  end

  def inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  @doc """
  Boot sweep: kill this edge's daemons under `root` whose run dir is not in
  `keep` (sessions still live). Identity is re-checked before each kill.
  Returns the killed pids.
  """
  def sweep(root, keep, opts \\ []) do
    edge = opts[:edge] || Daemon.edge_id()
    keep = MapSet.new(keep, &Path.expand/1)
    victims = for {p, run, st} <- edge_procs(root, edge), not MapSet.member?(keep, Path.expand(run)), do: {p, st}
    killed = kill_verified(victims, opts[:sig] || "KILL", &(("POLIANKA_EDGE=" <> edge) in &1))
    if killed != [], do: Logger.info("daemon sweep: killed #{length(killed)} orphan jcode processes under #{root}")
    killed
  end

  @doc """
  Reap a finished or killed session's daemon: stop its processes, drop sockets and pid file. When
  the run's jcode supervisor is connected over the host link it is asked first (`jcode.stop` with
  `reason`, up to 10 s: it cancels its tasks and stops Rust); the kill and cgroup kill stay as the
  backstop and should then find nothing. If the link drops before the reply (the supervisor's link
  crashed while it was stopping), the reply is lost but the stop goes on: wait out the rest of the
  10 s for the supervisor VM to finish and exit before the kill.
  """
  def reap(run, reason \\ :user, timeout \\ 10_000) do
    if Polianka.Host.connected?(run) do
      deadline = System.monotonic_time(:millisecond) + timeout

      case Polianka.Host.stop(run, reason, timeout) do
        :ok ->
          :ok

        {:error, :closed} ->
          if not await_vm_exit(run, deadline),
            do: Logger.warning("daemon reap #{run}: host link closed mid-stop and the supervisor is still up, killing")

        err ->
          Logger.warning("daemon reap #{run}: host stop failed (#{inspect(err)}), killing")
      end
    end

    killed = kill_procs(run, "KILL")
    kill_cgroup(run)
    p = Daemon.paths(run)
    for f <- [p.api, p.main, p.pid, p.bin, Polianka.Host.token_file(run)], do: File.rm(f)
    Polianka.Host.revoke(run)
    killed
  end

  # true once no jcode supervisor VM of `run` is left, false at `deadline`
  defp await_vm_exit(run, deadline) do
    cond do
      not Enum.any?(procs(run), &supervisor_vm?/1) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(100)
        await_vm_exit(run, deadline)
    end
  end

  @doc """
  Kills whatever is left in the run's own cgroup leaf (a process that cleared its environment, so the
  JCODE_RUNTIME_DIR match missed it) and removes the leaf. No-op without a leaf. Returns the killed pids.
  """
  def kill_cgroup(run), do: Polianka.Safe.run(:daemon_kill_cgroup, fn -> do_kill_cgroup(run) end, [])

  def do_kill_cgroup(run) do
    with {:ok, txt} <- File.read("/proc/self/cgroup"),
         dir when is_binary(dir) <- cgroup_target(run, txt),
         true <- File.dir?(dir) do
      pids =
        case File.read(Path.join(dir, "cgroup.procs")) do
          {:ok, b} -> String.split(b)
          _ -> []
        end

      # cgroup.kill (kernel 5.14+) takes the whole subtree at once; older kernels get a signal per pid
      if Raw.write(:kernel, Path.join(dir, "cgroup.kill"), "1") != :ok and pids != [],
        do: System.cmd("kill", ["-KILL" | pids], stderr_to_stdout: true, env: [])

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

  def norm_masks(l) do
    for m <- l,
        is_binary(m),
        not String.starts_with?(m, "/run/user/"),
        do: String.replace(m, ~r{/releases/[^/]+/}, "/releases/*/")
  end

  @infra ~w(api-bridge serve bwrap socat polianka-egress)
  # the jcode supervisor's own VM: plumbing, not work
  @vm ~w(beam.smp erl_child_setup inet_gethost epmd jcode-supervisor erlexec)
  @doc """
  Processes of this run other than the daemon itself and its sandbox plumbing: kernels, background
  jobs, servers. For a run whose jcode supervisor is connected over the host link: its running
  tasks (`work.list`) first, then the scan for what is not a task (without the tasks' process
  trees and the supervisor's VM).
  """
  def child_procs(run, pids \\ nil) do
    case Polianka.Host.connected?(run) && Polianka.Host.work(run, timeout: 5_000) do
      {:ok, tasks} ->
        linked_procs(run, tasks, pids)

      # not connected (no host link, refused, reconnecting, or the hub restarted and lost its
      # tokens): the plain scan, still without the supervisor's own VM. The VM is told apart by its
      # environment, not by hub memory: only it carries RELEASE_NAME=jcode_supervisor or
      # POLIANKA_HOST_SOCK (Rust and the tasks get both stripped), so a user's `iex` or
      # `mix phx.server` still counts as work.
      _ ->
        for {pid, label} <- scan_child_procs(run, pids), not supervisor_vm?(pid), do: {pid, label}
    end
  end

  # a connected run: its running tasks, then what the scan finds outside their trees and the VM
  defp linked_procs(run, tasks, pids) do
    running = for %{"state" => "running", "os_pid" => pid} = t <- tasks, is_integer(pid), do: {to_string(pid), t}
    tree = Enum.flat_map(running, fn {pid, _} -> [pid | Bridge.descendants(pid, "/proc", 0)] end)
    from_tasks = for {pid, t} <- running, do: {pid, task_label(pid, t)}
    rest = for {pid, label} <- scan_child_procs(run, pids), pid not in tree, not supervisor_vm?(pid), do: {pid, label}
    from_tasks ++ rest
  end

  defp task_label(pid, t) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, cmd} when cmd != "" -> cmd_label(String.split(cmd, <<0>>, trim: true))
      _ -> "task " <> to_string(t["task_id"])
    end
  end

  defp vm_proc?(pid) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, cmd} -> cmd |> String.split(<<0>>, trim: true) |> Enum.take(1) |> Enum.any?(&(Path.basename(&1) in @vm))
      _ -> false
    end
  end

  # a VM process of the jcode supervisor: its environment has RELEASE_NAME=jcode_supervisor (the
  # release start script) or POLIANKA_HOST_SOCK (a host-linked run)
  @vm_env ["RELEASE_NAME=jcode_supervisor", "POLIANKA_HOST_SOCK="]
  defp supervisor_vm?(pid) do
    vm_proc?(pid) and
      case File.read("/proc/#{pid}/environ") do
        {:ok, env} -> env |> String.split(<<0>>) |> Enum.any?(&String.starts_with?(&1, @vm_env))
        _ -> false
      end
  end

  defp cmd_label(args), do: Enum.join(Enum.take(args, 3), " ") |> String.slice(0, 80)

  defp scan_child_procs(run, pids) do
    bridge =
      case File.read(Daemon.paths(run).pid) do
        {:ok, b} -> b |> String.split() |> List.first()
        _ -> nil
      end

    for pid <- pids || procs(run),
        pid != bridge,
        {:ok, cmd} <- [File.read("/proc/#{pid}/cmdline")],
        args = String.split(cmd, <<0>>, trim: true),
        args != [],
        not Enum.any?(args, &(Path.basename(&1) in @infra)),
        do: {pid, cmd_label(args)}
  rescue
    _ -> []
  end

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
  def cgroup_for(run) do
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
  def cgroup_move(nil), do: ""

  def cgroup_move(target) do
    msg = "polianka: daemon stays in the node's cgroup, cannot move into #{target}"

    "if mkdir -p #{shq(target)} 2>/dev/null && echo $$ > #{shq(Path.join(target, "cgroup.procs"))}; " <>
      "then :; else rmdir #{shq(target)} 2>/dev/null; echo #{shq(msg)} >&2; fi; "
  end

  def shq(s), do: "'" <> String.replace(to_string(s), "'", "'\\''") <> "'"

  # Linux caps one exec argument at 128 KiB (MAX_ARG_STRLEN): a bwrap argv with
  # hundreds of overlays, quoted twice inside `sh -c '...'`, exceeds it and the
  # exec fails with E2BIG (exit 7, no output). A large script goes to
  # `<run>/launch.sh` instead, so the command line stays small.
  @inline_script_max 16_384
  @doc "The `sh` invocation of a daemon launch script: inline when small, else from `<run>/launch.sh`."
  def launch_script(run, script) when byte_size(script) <= @inline_script_max or run == nil,
    do: "sh -c " <> shq(script)

  def launch_script(run, script) do
    path = Path.join(run, "launch.sh")
    Polianka.Persist.put_bytes!(:run_file, path, script <> "\n")
    "sh " <> shq(path)
  end
end
