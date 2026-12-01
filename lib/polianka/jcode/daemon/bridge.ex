defmodule Polianka.Jcode.Daemon.Bridge do
  @moduledoc "Daemon bridge pid file, /proc socket listeners and ghost-listener cleanup."
  require Logger
  alias Polianka.Fs
  alias Polianka.Jcode.Daemon
  alias Polianka.Jcode.Daemon.Procs

  @doc """
  The pid-file bridge as `[{pid, start}]` when it is provably this run's bridge
  (start time matches the record, cmdline has `api-bridge` and its env has this
  run dir); `[]` otherwise.
  """
  def pid_bridge(run) do
    with {:ok, txt} <- File.read(Daemon.paths(run).pid),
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
  def stop_pid_bridge(run, opts) do
    want = "JCODE_RUNTIME_DIR=" <> run
    term_kill(pid_bridge(run), &(want in &1), opts[:term_ms] || 3000)
  end

  @doc false
  def term_kill(stamped, env_ok, term_ms) do
    live = Procs.kill_verified(stamped, "TERM", env_ok)
    deadline = Daemon.now() + term_ms
    wait_gone(stamped, deadline)
    Procs.kill_verified(stamped, "KILL", env_ok)
    live
  end

  def wait_gone(stamped, deadline) do
    alive = for {p, st} <- stamped, start_time(p) == {:ok, st}, do: p

    if alive != [] and Daemon.now() < deadline,
      do:
        (
          Process.sleep(50)
          wait_gone(stamped, deadline)
        )
  end

  @doc "True when the recorded bridge pid still runs and is the same process (start time matches)."
  def bridge_running?(run) do
    with {:ok, txt} <- File.read(Daemon.paths(run).pid),
         [pid | rest] <- String.split(String.trim(txt)),
         {:ok, st} <- start_time(pid) do
      # a bare pid (start time not yet recorded) only counts when that
      # process is a bridge of this run dir, not some reused pid
      rest == [st] or (rest == [] and bridge_proc?(pid, run))
    else
      _ -> false
    end
  end

  def bridge_proc?(pid, run) do
    with {:ok, cmd} <- File.read("/proc/#{pid}/cmdline"),
         {:ok, env} <- File.read("/proc/#{pid}/environ") do
      "api-bridge" in String.split(cmd, <<0>>) and ("JCODE_RUNTIME_DIR=" <> run) in String.split(env, <<0>>)
    else
      _ -> false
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
  def rsplit(_, stat) do
    case :binary.matches(stat, ")") do
      [] ->
        :error

      ms ->
        {pos, 1} = List.last(ms)
        [binary_part(stat, 0, pos), binary_part(stat, pos + 1, byte_size(stat) - pos - 1)]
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
        for line <- tl(String.split(txt, "\n")),
            [_num, _ref, _proto, flags, _type, "01", inode, path] <-
              [String.split(line, " ", trim: true, parts: 8) |> Enum.map(&String.trim/1)],
            path == sock,
            listening_flags?(flags),
            do: inode

      _ ->
        []
    end
  end

  def listening_flags?(flags) do
    case Integer.parse(flags, 16) do
      {f, ""} -> Bitwise.band(f, 0x10000) != 0
      _ -> false
    end
  end

  def socket_pids(inodes, proc, pids \\ nil) do
    links = MapSet.new(inodes, &"socket:[#{&1}]")

    for pid <-
          pids ||
            (case File.ls(proc) do
               {:ok, l} -> l
               _ -> []
             end),
        String.match?(pid, ~r/^\d+$/),
        {:ok, fds} <- [Fs.ls(Path.join([proc, pid, "fd"]))],
        Enum.any?(fds, fn fd ->
          case File.read_link(Path.join([proc, pid, "fd", fd])) do
            {:ok, l} -> MapSet.member?(links, l)
            _ -> false
          end
        end),
        do: pid
  end

  @doc """
  True when a pid outside our daemon's processes listens on the main socket (cheap: no /proc-wide
  scan in the normal case). Never for a run whose jcode supervisor is connected over the host link:
  that one owns its processes and is stopped through `Polianka.Host.stop/3`.
  """
  def ghost?(run, opts \\ []), do: not Polianka.Host.connected?(run) and unowned_listeners(run, opts) != []

  # Listener pids on `run`'s main socket that are not ours. The normal case (the
  # listener is the daemon we launched, or a descendant of it) costs a few reads of
  # the pid-file process subtree; only an inode nobody in that subtree holds sends
  # us to the /proc-wide fd scan plus environ scan (hundreds of ms to tens of
  # seconds on a busy host, which used to sit on every spawn's connect path).
  def unowned_listeners(run, opts) do
    proc = opts[:proc] || "/proc"

    case listen_inodes(Daemon.paths(run).main, proc) do
      [] ->
        []

      inodes ->
        tree = own_tree(run, proc)

        if tree != [] and covered?(inodes, tree, proc) do
          []
        else
          socket_pids(MapSet.new(inodes), proc) -- Procs.procs(run)
        end
    end
  end

  # pids of the pid-file process and everything below it (no scan: /proc/<pid>/task/*/children)
  def own_tree(run, proc) do
    with {:ok, txt} <- File.read(Daemon.paths(run).pid),
         [pid | _] <- String.split(txt),
         true <- File.exists?(Path.join(proc, pid)) do
      [pid | descendants(pid, proc, 0)]
    else
      _ -> []
    end
  end

  def descendants(_pid, _proc, depth) when depth > 6, do: []

  def descendants(pid, proc, depth) do
    tasks =
      case Fs.ls(Path.join([proc, pid, "task"])) do
        {:ok, l} -> l
        _ -> []
      end

    kids =
      for t <- tasks,
          {:ok, txt} <- [Fs.read(Path.join([proc, pid, "task", t, "children"]))],
          k <- String.split(txt),
          do: k

    kids = Enum.uniq(kids)
    kids ++ Enum.flat_map(kids, &descendants(&1, proc, depth + 1))
  end

  # every listening inode is held by a process of our tree
  def covered?(inodes, tree, proc) do
    held =
      for pid <- tree,
          {:ok, fds} <- [Fs.ls(Path.join([proc, pid, "fd"]))],
          fd <- fds,
          {:ok, "socket:[" <> rest} <- [Fs.read_link(Path.join([proc, pid, "fd", fd]))],
          do: String.trim_trailing(rest, "]")

    Enum.all?(inodes, &(&1 in held))
  end

  @doc """
  Kills processes listening on `run`'s main socket that are not ours (no
  JCODE_RUNTIME_DIR=run), e.g. a server a TUI spawned while our daemon was down.
  SIGTERM, then SIGKILL after `opts[:term_ms]` (2 s). If a ghost held the path and
  the main socket now refuses while our processes live, ours lost the path: they
  are killed so the normal reconnect relaunches. Returns the killed pids. Nothing for a run whose
  jcode supervisor is connected over the host link.
  """
  def kill_ghosts(run, opts \\ []) do
    main = Daemon.paths(run).main

    case if(Polianka.Host.connected?(run), do: [], else: unowned_listeners(run, opts)) do
      [] ->
        []

      ghosts ->
        ours = Procs.procs(run)
        want = "JCODE_RUNTIME_DIR=" <> run
        killed = term_kill(Procs.stamp(ghosts -- ours), &(want not in &1), opts[:term_ms] || 2000)
        lost = ours != [] and Procs.main_state(main) == :down

        Logger.warning(
          "daemon #{run}: killed ghost listeners #{inspect(killed)} on #{main}" <>
            if(lost, do: "; our server lost the path, killing it", else: "")
        )

        if lost, do: Procs.kill_procs(run, "KILL")
        killed
    end
  end
end
