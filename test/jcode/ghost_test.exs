defmodule Polianka.Jcode.GhostTest do
  use ExUnit.Case, async: false
  alias Polianka.Jcode.Daemon

  defp tmp do
    d = Path.join(System.tmp_dir!(), "ghost-#{System.unique_integer([:positive])}")
    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf(d) end)
    d
  end

  test "listeners parses a fake /proc tree" do
    proc = tmp()
    sock = "/run/x/jcode.sock"
    File.mkdir_p!(Path.join(proc, "net"))

    File.write!(Path.join(proc, "net/unix"), """
    Num       RefCount Protocol Flags    Type St Inode Path
    0000000000000000: 00000002 00000000 00010000 0001 01 111 #{sock}
    0000000000000000: 00000002 00000000 00000000 0001 03 222 #{sock}
    0000000000000000: 00000002 00000000 00010000 0001 01 333 /other.sock
    0000000000000000: 00000002 00000000 00000000 0001 01 444 #{sock}
    0000000000000000: 00000002 00000000 00000000 0001 03 555
    """)

    for {pid, links} <- [
          {"10", ["socket:[111]", "/dev/null"]},
          {"11", ["socket:[222]"]},
          {"12", ["socket:[333]"]},
          {"13", ["socket:[444]"]}
        ] do
      fd = Path.join([proc, pid, "fd"])
      File.mkdir_p!(fd)
      links |> Enum.with_index() |> Enum.each(fn {l, i} -> File.ln_s!(l, Path.join(fd, "#{i}")) end)
    end

    File.mkdir_p!(Path.join(proc, "self"))
    assert Daemon.listen_inodes(sock, proc) == ["111"]
    assert Daemon.listeners(sock, proc: proc) == ["10"]
    assert Daemon.listeners("/nope", proc: proc) == []
    assert Daemon.listeners(sock, proc: Path.join(proc, "missing")) == []
  end

  defp listen(sock, env) do
    py = System.find_executable("python3") || flunk("python3 needed")

    code =
      "import socket,time,sys;import os;os.path.exists(sys.argv[1]) and os.unlink(sys.argv[1]);s=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1]);s.listen(4);time.sleep(60)"

    port = Port.open({:spawn_executable, py}, [:binary, args: ["-c", code, sock], env: env])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true) end)
    wait_until(fn -> Integer.to_string(pid) in Daemon.listeners(sock) end)
    Integer.to_string(pid)
  end

  defp wait_until(f, n \\ 100) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("timeout")

      true ->
        Process.sleep(50)
        wait_until(f, n - 1)
    end
  end

  test "kill_ghosts kills only the foreign listener" do
    run = tmp()
    main = Daemon.paths(run).main
    # the TUI's server binds first, then ours unlinks the file and binds the same path
    ghost = listen(main, [{~c"JCODE_RUNTIME_DIR", false}])
    ours = listen(main, [{~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}])
    assert Enum.sort(Daemon.listeners(main)) == Enum.sort([ghost, ours])
    assert ours in Daemon.procs(run)
    assert Daemon.ghost?(run)
    assert Daemon.kill_ghosts(run, term_ms: 2000) == [ghost]
    wait_until(fn -> not File.exists?("/proc/#{ghost}") or Daemon.start_time(ghost) == :error or zombie?(ghost) end)
    assert File.exists?("/proc/#{ours}") and not zombie?(ours)
    refute Daemon.ghost?(run)
  end

  test "our own listener on main is not a ghost" do
    run = tmp()
    main = Daemon.paths(run).main
    ours = listen(main, [{~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}])
    refute Daemon.ghost?(run)
    assert Daemon.kill_ghosts(run) == []
    assert File.exists?("/proc/#{ours}")
  end

  test "a listener named by the pid file is ours even without the run env (no environ scan needed)" do
    run = tmp()
    main = Daemon.paths(run).main
    pid = listen(main, [{~c"JCODE_RUNTIME_DIR", false}])
    refute pid in Daemon.procs(run)
    assert Daemon.ghost?(run)
    File.write!(Daemon.paths(run).pid, pid <> "\n")
    refute Daemon.ghost?(run)
    assert Daemon.kill_ghosts(run) == []
    assert File.exists?("/proc/#{pid}") and not zombie?(pid)
  end

  test "a listener below the pid-file process (a wrapper shell) is ours" do
    run = tmp()
    main = Daemon.paths(run).main
    py = System.find_executable("python3") || flunk("python3 needed")
    sh = System.find_executable("sh")

    code =
      "import socket,time,sys;import os;os.path.exists(sys.argv[1]) and os.unlink(sys.argv[1]);s=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1]);s.listen(4);time.sleep(60)"

    port = Port.open({:spawn_executable, sh}, [:binary, args: ["-c", "#{py} -c '#{code}' #{main} & wait"]])
    {:os_pid, wrapper} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("pkill", ["-KILL", "-P", "#{wrapper}"], stderr_to_stdout: true)
      System.cmd("kill", ["-KILL", "#{wrapper}"], stderr_to_stdout: true)
    end)

    wait_until(fn -> Daemon.listen_inodes(main) != [] end)
    File.write!(Daemon.paths(run).pid, "#{wrapper}")
    refute Daemon.ghost?(run)
    assert Daemon.kill_ghosts(run) == []
  end

  test "a foreign listener is still a ghost when the pid file names another live process" do
    run = tmp()
    main = Daemon.paths(run).main
    ghost = listen(main, [{~c"JCODE_RUNTIME_DIR", false}])
    other = Port.open({:spawn_executable, System.find_executable("sleep")}, [:binary, args: ["60"]])
    {:os_pid, other_pid} = Port.info(other, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{other_pid}"], stderr_to_stdout: true) end)
    File.write!(Daemon.paths(run).pid, "#{other_pid}")
    assert Daemon.ghost?(run)
    assert Daemon.kill_ghosts(run, term_ms: 2000) == [ghost]
  end

  defp zombie?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, s} -> s |> String.split(")") |> List.last() |> String.split() |> hd() == "Z"
      _ -> true
    end
  end
end
