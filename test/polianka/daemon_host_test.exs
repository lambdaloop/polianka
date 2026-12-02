defmodule Polianka.Jcode.DaemonHostTest do
  # the host link is one named supervisor per node: not async
  use ExUnit.Case, async: false

  alias Polianka.FakeJcodeSupervisor, as: Fake
  alias Polianka.Host
  alias Polianka.Jcode.Daemon
  alias Polianka.Sandbox.Session, as: SbSession

  @link_env ~w(JCODE_SUPERVISOR_BIN POLIANKA_HOST_SOCK POLIANKA_HOST_TOKEN POLIANKA_HOST_TOKEN_FILE POLIANKA_TOPIC_ID POLIANKA_HUB_SESSION)

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-dht-#{System.unique_integer([:positive])}")
    for d <- ~w(run repo/w home uhome rel/bin), do: File.mkdir_p!(Path.join(dir, d))
    sup = Path.join(dir, "rel/bin/jcode-supervisor")
    File.write!(sup, "#!/bin/sh\n")
    File.chmod!(sup, 0o755)

    on_exit(fn ->
      Daemon.kill_procs(Path.join(dir, "run"), "KILL")
      File.rm_rf(dir)
    end)

    {:ok, dir: dir, run: Path.join(dir, "run"), sup: sup, sock: Path.join(dir, "h/host.sock")}
  end

  defp sb(dir) do
    SbSession.input(
      id: "s1",
      access: %{"write" => ["w"]},
      repo: Path.join(dir, "repo"),
      cwd: Path.join(dir, "repo"),
      home: Path.join(dir, "home"),
      run: Path.join(dir, "run"),
      user_home: Path.join(dir, "uhome"),
      landlock: nil
    )
  end

  defp opts(dir, run), do: [home: Path.join(dir, "home"), edge: "e", run: run, topic: "topic-1", id: "sess-1"]

  # env and the recorded sandbox of one launch
  defp launch(dir, run) do
    p = Daemon.paths(run)
    env = Daemon.launch_env(opts(dir, run), run, p)
    cmd = Daemon.launch_cmd([run: run, sandbox: sb(dir)], "/bin/jc", p, "A=1", "")
    {env, cmd, File.read!(Path.join(run, "sandbox.json"))}
  end

  defp start_host(sock) do
    start_supervised!({Host, path: sock, create_dir: true})
    Polianka.Config.put_test(:host_link, true)
  end

  test "off: env and sandbox are byte-identical whatever else is configured", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    base = launch(dir, run)
    {env, _, _} = base
    assert Enum.all?(@link_env, &(List.keyfind(env, &1, 0) == nil))

    # a supervisor configured but the link off
    Polianka.Config.put_test(:jcode_supervisor, sup)
    assert launch(dir, run) == base

    # the host link running but switched off in config
    start_supervised!({Host, path: sock, create_dir: true})
    Polianka.Config.put_test(:host_link, false)
    assert launch(dir, run) == base

    # on without a supervisor binary: still unchanged
    Polianka.Config.put_test(:host_link, true)
    Polianka.Config.put_test(:jcode_supervisor, nil)
    assert launch(dir, run) == base
    assert Host.list() == []
  end

  test "on: the launch env carries the token and identity, the sandbox sees socket and release", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    {env, _cmd, json} = launch(dir, run)
    m = Map.new(env)

    assert m["JCODE_SUPERVISOR_BIN"] == sup
    assert m["POLIANKA_HOST_SOCK"] == sock
    assert m["POLIANKA_TOPIC_ID"] == "topic-1"
    assert m["POLIANKA_HUB_SESSION"] == "sess-1"
    assert %{token: tok, topic_id: "topic-1", session_id: "sess-1"} = Host.lookup(run)
    # the token itself is never in the env: a 0600 file the supervisor reads once
    refute Map.has_key?(m, "POLIANKA_HOST_TOKEN")
    assert m["POLIANKA_HOST_TOKEN_FILE"] == Host.token_file(run)
    assert File.read!(Host.token_file(run)) == tok
    assert Bitwise.band(File.stat!(Host.token_file(run)).mode, 0o077) == 0

    rec = JSON.decode!(json)
    # both live under the host /tmp (hidden by the private /tmp): bound again, then read-only
    assert Path.dirname(sock) in rec["rw"]
    assert inspect(rec["ro_overlays"]) =~ Path.join(dir, "rel")
    assert inspect(rec["ro_overlays"]) =~ Path.dirname(sock)

    # the same token on a relaunch of the run
    {env2, _, _} = launch(dir, run)
    assert token_of(env2) == tok
  end

  test "on with a supervisor that is not executable: the launch stays unlinked", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    base = launch(dir, run)
    start_host(sock)
    File.chmod!(sup, 0o644)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    assert launch(dir, run) == base
    refute File.exists?(Host.token_file(run))
  end

  test "reap stops a connected run through the host first", %{dir: dir, run: run, sup: sup, sock: sock} do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    {env, _, _} = launch(dir, run)
    fake = connected(sock, token_of(env), fn _ -> %{} end)

    Daemon.reap(run)
    assert_receive {:fake, ^fake, %{type: "jcode.stop", body: %{"reason" => "user"}}}
    refute File.exists?(Host.token_file(run))
    # the run is forgotten: its token no longer connects
    assert Host.lookup(run) == nil
  end

  test "a link that drops mid-stop (reply lost): reap lets the supervisor finish instead of killing it", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    {env, _, _} = launch(dir, run)
    fake = connected(sock, token_of(env), fn _ -> :noreply end)
    # the supervisor VM, still finishing its stop: it exits by itself 1.5 s later
    vm = Path.join(dir, "beam.smp")
    File.ln_s!(System.find_executable("sleep"), vm)
    env_vm = [{~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}, {~c"RELEASE_NAME", ~c"jcode_supervisor"}]
    port = Port.open({:spawn_executable, vm}, [:binary, :exit_status, args: ["1.5"], env: env_vm])

    reaper = Task.async(fn -> Daemon.reap(run) end)
    assert_receive {:fake, ^fake, %{type: "jcode.stop"}}, 5_000
    Fake.close(fake)

    # its own exit (status 0), not the backstop SIGKILL
    assert_receive {^port, {:exit_status, 0}}, 5_000
    Task.await(reaper, 10_000)
  end

  test "closing a topic stops its connected run with the reason topic_closed", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    {env, _, _} = launch(dir, run)
    fake = connected(sock, token_of(env), fn _ -> %{} end)

    Polianka.Edge.Runtime.Stale.reap_closed(run)
    assert_receive {:fake, ^fake, %{type: "jcode.stop", body: %{"reason" => "topic_closed"}}}
    assert Host.lookup(run) == nil
  end

  test "reap without a connection is the plain kill", %{run: run, sock: sock} do
    start_host(sock)
    assert Daemon.reap(run) == []
    refute_received {:fake, _, _}
  end

  test "child_procs of a connected run: its running tasks first", %{dir: dir, run: run, sup: sup, sock: sock} do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    {env, _, _} = launch(dir, run)
    me = System.pid() |> String.to_integer()

    tasks = [
      %{"task_id" => "t1", "state" => "running", "os_pid" => me, "started_at" => "2026-01-01T00:00:00Z"},
      %{"task_id" => "t2", "state" => "completed", "os_pid" => 1, "started_at" => "2026-01-01T00:00:00Z"}
    ]

    connected(sock, token_of(env), fn
      %{type: "work.list"} -> %{"tasks" => tasks, "schedules" => []}
      _ -> %{}
    end)

    assert [{pid, label}] = Daemon.child_procs(run)
    assert pid == to_string(me)
    assert is_binary(label) and label != ""
  end

  test "ghosts are never reported or killed for a connected run", %{dir: dir, run: run, sup: sup, sock: sock} do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    {env, _, _} = launch(dir, run)

    # someone else listens on the run's main socket
    main = Daemon.paths(run).main
    {:ok, ls} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, main}, active: false])
    on_exit(fn -> :gen_tcp.close(ls) end)
    assert Daemon.ghost?(run)

    connected(sock, token_of(env), fn _ -> %{} end)
    refute Daemon.ghost?(run)
    assert Daemon.kill_ghosts(run) == []
  end

  test "a kept server's new bridge gets no token: nothing would read and delete its file", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    env = Daemon.launch_env(opts(dir, run) ++ [host_link: false], run, Daemon.paths(run))
    assert Enum.all?(@link_env, &(List.keyfind(env, &1, 0) == nil))
    refute File.exists?(Host.token_file(run))
    assert Host.lookup(run) == nil
  end

  test "link off: a run's own VM process (iex, mix phx.server) still counts as work", %{dir: dir, run: run} do
    vm = Path.join(dir, "beam.smp")
    File.ln_s!(System.find_executable("sleep"), vm)

    port =
      Port.open({:spawn_executable, vm}, [
        :binary,
        args: ["30"],
        env: [{~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}]
      ])

    {:os_pid, os} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", to_string(os)], env: []) end)

    assert wait_until(fn -> Enum.any?(Daemon.child_procs(run), fn {pid, _} -> pid == to_string(os) end) end)
  end

  test "a host-linked supervisor VM is plumbing even when the hub holds no token (after a restart)", %{
    dir: dir,
    run: run
  } do
    vm = Path.join(dir, "beam.smp")
    File.ln_s!(System.find_executable("sleep"), vm)
    start = fn env -> Port.open({:spawn_executable, vm}, [:binary, args: ["30"], env: env]) end
    run_env = {~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}
    linked = start.([run_env, {~c"POLIANKA_HOST_SOCK", ~c"/tmp/none.sock"}])
    user = start.([run_env])
    {:os_pid, l} = Port.info(linked, :os_pid)
    {:os_pid, u} = Port.info(user, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", to_string(l), to_string(u)], env: []) end)

    assert Host.lookup(run) == nil
    assert wait_until(fn -> Enum.any?(Daemon.child_procs(run), fn {pid, _} -> pid == to_string(u) end) end)
    refute Enum.any?(Daemon.child_procs(run), fn {pid, _} -> pid == to_string(l) end)
  end

  test "the supervisor VM of an unlinked run (host link off) is plumbing, a user's VM is work", %{dir: dir, run: run} do
    vm = Path.join(dir, "beam.smp")
    File.ln_s!(System.find_executable("sleep"), vm)
    start = fn env -> Port.open({:spawn_executable, vm}, [:binary, args: ["30"], env: env]) end
    run_env = {~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}
    sup = start.([run_env, {~c"RELEASE_NAME", ~c"jcode_supervisor"}])
    user = start.([run_env, {~c"RELEASE_NAME", ~c"my_app"}])
    {:os_pid, s} = Port.info(sup, :os_pid)
    {:os_pid, u} = Port.info(user, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", to_string(s), to_string(u)], env: []) end)

    assert wait_until(fn -> Enum.any?(Daemon.child_procs(run), fn {pid, _} -> pid == to_string(u) end) end)
    refute Enum.any?(Daemon.child_procs(run), fn {pid, _} -> pid == to_string(s) end)
  end

  test "a real launch: the node's own host vars never reach the daemon and an unread token file is removed", %{
    dir: dir,
    run: run,
    sup: sup,
    sock: sock
  } do
    start_host(sock)
    Polianka.Config.put_test(:jcode_supervisor, sup)
    # a node started from a linked shell: its own copies must not leak into the run
    leaked = [{"POLIANKA_HOST_TOKEN", "node-secret"}, {"POLIANKA_HOST_TOKEN_FILE", "/node/token"}]
    for {k, v} <- leaked, do: System.put_env(k, v)
    on_exit(fn -> for {k, _} <- leaked, do: System.delete_env(k) end)

    # fake jcode that records its env and never reads the token (as a jcode without the supervisor)
    bin = Path.join(dir, "fake-jcode")
    seen = Path.join(dir, "env.txt")

    File.write!(bin, """
    #!/bin/sh
    env > #{seen}
    exec python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' "$4" api-bridge
    """)

    File.chmod!(bin, 0o755)
    assert {:ok, :launched} = Daemon.ensure(opts(dir, run) ++ [jcode_bin: bin])

    env = seen |> File.read!() |> String.split("\n") |> Enum.map(&String.split(&1, "=", parts: 2))
    m = for [k, v] <- env, into: %{}, do: {k, v}
    assert m["POLIANKA_HOST_SOCK"] == sock
    refute Map.has_key?(m, "POLIANKA_HOST_TOKEN")
    assert m["POLIANKA_HOST_TOKEN_FILE"] == Host.token_file(run)
    refute File.exists?(Host.token_file(run))
  end

  defp wait_until(f, n \\ 50) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(100) && wait_until(f, n - 1)
    end
  end

  # what the supervisor would read from POLIANKA_HOST_TOKEN_FILE
  defp token_of(env), do: File.read!(Map.new(env)["POLIANKA_HOST_TOKEN_FILE"])

  defp connected(sock, token, handler) do
    fake = Fake.start(sock, token, handler: handler)
    assert_receive {:fake_hello, ^fake, %{ok: true}}, 5_000
    fake
  end
end
