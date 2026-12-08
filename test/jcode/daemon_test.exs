defmodule Polianka.Jcode.DaemonTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Daemon
  alias Polianka.Jcode.Ping

  setup do
    run = Path.join(System.tmp_dir!(), "pe-dt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(run)
    on_exit(fn -> File.rm_rf(run) end)
    {:ok, run: run}
  end

  test "missing socket probes :down, a listening socket :up", %{run: run} do
    assert Daemon.probe(run) == :down
    {:ok, l} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, Daemon.paths(run).api}, active: false])
    assert Daemon.probe(run) == :up
    :gen_tcp.close(l)
    # stale socket file, nobody listening
    assert Daemon.probe(run) == :down
  end

  test "bridge identity uses pid plus /proc start time", %{run: run} do
    me = System.pid()
    {:ok, st} = Daemon.start_time(me)
    File.write!(Daemon.paths(run).pid, "#{me} #{st}\n")
    assert Daemon.bridge_running?(run)
    File.write!(Daemon.paths(run).pid, "#{me} 1\n")
    refute Daemon.bridge_running?(run)
    File.write!(Daemon.paths(run).pid, "999999999\n")
    refute Daemon.bridge_running?(run)
  end

  # fake jcode: `api-bridge --api-socket PATH` listens on PATH, logs each launch
  defp fake_bin(run) do
    bin = Path.join(run, "fake-jcode")

    File.write!(bin, """
    #!/bin/sh
    echo launch >> #{run}/launches
    sleep 0.3
    exec python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' "$4" api-bridge
    """)

    File.chmod!(bin, 0o755)
    on_exit(fn -> Daemon.kill_procs(run, "KILL") end)
    bin
  end

  test "a probe of :unknown with a live bridge never relaunches", %{run: run} do
    me = System.pid()
    {:ok, st} = Daemon.start_time(me)
    File.write!(Daemon.paths(run).pid, "#{me} #{st}\n")
    n = :counters.new(1, [])

    probe = fn _, _ ->
      :counters.add(n, 1, 1)
      :unknown
    end

    # the pid file names this test VM (not a bridge of the run): never a kill target
    assert Daemon.ensure(run: run, jcode_bin: "/bin/false", probe_fun: probe) == {:error, :daemon_unresponsive}
    assert :counters.get(n, 1) == 1
    refute File.exists?(Path.join(run, "launches"))
  end

  test "B215: the ensure lease is renewed while the launch is still running", %{run: run} do
    me = self()

    probe = fn _, _ ->
      send(me, {:lease_at, File.read!(Daemon.lease_path(run))})
      Process.sleep(900)
      send(me, {:lease_at, File.read!(Daemon.lease_path(run))})
      :up
    end

    assert {:ok, :reused} =
             Daemon.ensure(run: run, lease_ms: 300, jcode_bin: "/bin/false", probe_fun: probe)

    assert_received {:lease_at, first}
    assert_received {:lease_at, last}
    at = fn txt -> txt |> String.split() |> List.last() |> String.to_integer() end
    assert at.(last) > at.(first)
    refute File.exists?(Daemon.lease_path(run))
  end

  test "a bare pid only counts when it is this run's bridge", %{run: run} do
    File.write!(Daemon.paths(run).pid, "#{System.pid()}\n")
    refute Daemon.bridge_running?(run)
  end

  test "concurrent ensure calls launch exactly once", %{run: run} do
    bin = fake_bin(run)

    res =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> Daemon.ensure(run: run, home: run, jcode_bin: bin) end) end)
      |> Enum.map(&Task.await(&1, 40_000))

    assert Enum.sort(res) == [{:ok, :launched}, {:ok, :reused}, {:ok, :reused}, {:ok, :reused}]
    assert File.read!(Path.join(run, "launches")) == "launch\n"
    assert Daemon.bridge_running?(run)
  end

  test "burst: 5 sessions launch at once and each is ready within seconds", %{run: run} do
    runs = for i <- 1..5, do: Path.join(run, "r#{i}")
    for r <- runs, do: File.mkdir_p!(r)
    bin = fake_bin(run)
    on_exit(fn -> for r <- runs, do: Daemon.kill_procs(r, "KILL") end)

    # the fake bridge takes 300 ms itself: everything above that is the hub's own overhead
    times =
      runs
      |> Enum.map(fn r ->
        Task.async(fn ->
          t0 = System.monotonic_time(:millisecond)
          res = Daemon.ensure(run: r, home: r, jcode_bin: bin)
          {res, System.monotonic_time(:millisecond) - t0}
        end)
      end)
      |> Enum.map(&Task.await(&1, 60_000))

    assert Enum.all?(times, &match?({{:ok, :launched}, _}, &1)), inspect(times)
    ms = Enum.map(times, &elem(&1, 1))
    assert Enum.max(ms) < 10_000, "burst of 5 launches: #{inspect(ms)} ms"
  end

  test "when only the bridge died the live server is kept", %{run: run} do
    bin = fake_bin(run)
    main = Daemon.paths(run).main

    {_, 0} =
      System.cmd("sh", [
        "-c",
        "JCODE_RUNTIME_DIR=#{run} setsid -f python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' #{main} </dev/null >/dev/null 2>&1"
      ])

    Enum.find_value(1..50, fn _ ->
      File.exists?(main) ||
        (
          Process.sleep(50)
          nil
        )
    end)

    [server] = Daemon.procs(run)
    assert Daemon.probe(run) == :down
    File.write!(Daemon.paths(run).bin, "old-binary-id\n")
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    # B214: the kept server still runs the old binary, so its recorded id stays
    assert Daemon.launched_bin_id(run) == "old-binary-id"
    assert File.exists?("/proc/#{server}")
    assert server in Daemon.procs(run)
    # a second bridge death: only the bridge is replaced again
    [bridge] = Daemon.bridge_procs(run)
    Daemon.launch(run: run, home: run, jcode_bin: bin)
    assert File.exists?("/proc/#{server}")
    refute bridge in Daemon.bridge_procs(run)
  end

  test "the daemon keeps its state under its own home and drops inherited JCODE_ variables" do
    p = %{api: "/r/a.sock", main: "/r/m.sock"}
    env = Polianka.Jcode.Daemon.launch_env([home: "/h/home", edge: "e"], "/r", p)
    assert {"JCODE_STATE_DIR", "/h/home/state"} in env

    sys = %{
      "JCODE_STATE_DIR" => "/other/state",
      "JCODE_DEBUG_CONTROL" => "1",
      "JCODE_OPENAI_COMPAT_API_BASE" => "http://127.0.0.1:1/v1",
      "PATH" => "/bin"
    }

    assert Polianka.Jcode.Daemon.inherited_jcode_vars(env, sys) == ["JCODE_DEBUG_CONTROL"]
  end

  test "the daemon drops the node's POLIANKA_ and RELEASE_ variables" do
    env = [{"POLIANKA_SANDBOX", "code_rw"}]

    sys = %{
      "POLIANKA_DATA" => "/d",
      "POLIANKA_PORT" => "8442",
      "RELEASE_ROOT" => "/r",
      "POLIANKA_SANDBOX" => "x",
      "PATH" => "/bin"
    }

    assert Enum.sort(Polianka.Jcode.Daemon.node_vars(env, sys)) == ["POLIANKA_DATA", "POLIANKA_PORT", "RELEASE_ROOT"]
  end

  test "the daemon's PATH starts with the hub's entries" do
    env =
      Polianka.Jcode.Daemon.launch_env([home: "/h", edge: "e", path: "/rel/bin:/usr/bin"], "/r", %{
        api: "/a",
        main: "/m"
      })

    assert {"PATH", "/rel/bin:/usr/bin"} in env

    default = Polianka.Jcode.Daemon.launch_env([home: "/h", edge: "e"], "/r", %{api: "/a", main: "/m"})
    {_, dp} = List.keyfind(default, "PATH", 0)
    assert String.starts_with?(dp, Polianka.Actions.Runner.merge_path(System.get_env("PATH", ""), ""))
  end

  test "the daemon env matches the TS host settings" do
    env = Polianka.Jcode.Daemon.launch_env([home: "/h", edge: "e"], "/r", %{api: "/a", main: "/m"})

    for kv <- [
          {"JCODE_DISABLE_TELEMETRY", "1"},
          {"JCODE_INSTALL_DIR", ""},
          {"JCODE_WEBSEARCH_PREFER_NATIVE", "0"},
          {"JCODE_SWARM_MODEL", "inherit"}
        ],
        do: assert(kv in env)
  end

  test "the daemon's git is bounded to the session's root folder" do
    root = Path.join(System.tmp_dir!(), "pk-ceil-#{System.unique_integer([:positive])}/proj")
    env = Polianka.Jcode.Daemon.launch_env([home: "/h", edge: "e", cwd: root], "/r", %{api: "/a", main: "/m"})
    {_, ceil} = List.keyfind(env, "GIT_CEILING_DIRECTORIES", 0)
    assert Path.dirname(root) in String.split(ceil, ":")
  end

  defp poll(fun, ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> fun.() end)
    |> Enum.find(fn v ->
      v || (System.monotonic_time(:millisecond) > deadline and flunk("poll timed out")) ||
        (
          Process.sleep(20)
          false
        )
    end)
  end

  defp pidfile_pid(run), do: Daemon.paths(run).pid |> File.read!() |> String.split() |> hd()

  defp start_server(run) do
    main = Daemon.paths(run).main

    {_, 0} =
      System.cmd("sh", [
        "-c",
        "JCODE_RUNTIME_DIR=#{run} setsid -f python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' #{main} </dev/null >/dev/null 2>&1"
      ])

    poll(fn -> File.exists?(main) end)
    [server] = Daemon.procs(run)
    server
  end

  test "ping: true asks ready + ping once; an unanswered ping on a quiet bridge replaces it", %{run: run} do
    bin = fake_bin(run)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    pid = pidfile_pid(run)
    # the fake socket accepts but never answers: one ping, deadline 300 ms, nothing moved -> replaced
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin, ping: true, ping_ms: 300, term_ms: 300) ==
             {:ok, :launched}

    poll(fn -> not File.exists?("/proc/#{pid}") end)
    assert pidfile_pid(run) != pid
  end

  test "Ping.run answers :up on hello_ok then pong, :down without a socket", %{run: run} do
    assert Ping.run(run, 200) == :down
    {:ok, l} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, Daemon.paths(run).api}, active: false, packet: :line])
    me = self()

    spawn_link(fn ->
      {:ok, s} = :gen_tcp.accept(l)
      {:ok, h} = :gen_tcp.recv(s, 0, 2000)
      %{"id" => 1, "caps_wanted" => ["ready"]} = JSON.decode!(h)
      :gen_tcp.send(s, JSON.encode!(%{ev: "hello_ok", reply_to: 1}) <> "\n")
      :gen_tcp.send(s, JSON.encode!(%{ev: "ready", daemon_epoch: "e1"}) <> "\n")
      {:ok, p} = :gen_tcp.recv(s, 0, 2000)
      %{"id" => 2, "req" => "ping"} = JSON.decode!(p)
      :gen_tcp.send(s, JSON.encode!(%{ev: "pong", reply_to: 2}) <> "\n")
      send(me, :served)
    end)

    assert Ping.run(run, 2000) == :up
    assert_receive :served
    :gen_tcp.close(l)
  end

  test "an unresponsive daemon with activity in the window is never killed", %{run: run} do
    bin = fake_bin(run)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    pid = pidfile_pid(run)
    log = Daemon.paths(run).log

    probe = fn _, _ ->
      File.write!(log, "busy\n", [:append])
      :unknown
    end

    assert Daemon.ensure(run: run, home: run, jcode_bin: bin, probe_fun: probe) ==
             {:error, :daemon_unresponsive}

    assert File.exists?("/proc/#{pid}")
    assert File.read!(Path.join(run, "launches")) == "launch\n"
  end

  test "a hung silent bridge is replaced after the window; the live server is kept", %{run: run} do
    bin = fake_bin(run)
    server = start_server(run)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    pid = pidfile_pid(run)
    {_, 0} = System.cmd("kill", ["-STOP", pid])
    probe = fn r, t -> if File.exists?("/proc/#{pid}"), do: :unknown, else: Daemon.probe(r, t) end

    assert Daemon.ensure(run: run, home: run, jcode_bin: bin, probe_fun: probe, term_ms: 300) ==
             {:ok, :launched}

    poll(fn -> not File.exists?("/proc/#{pid}") end)
    assert pidfile_pid(run) != pid
    assert File.exists?("/proc/#{server}")
  end

  test "killing only the bridge keeps the server pid", %{run: run} do
    bin = fake_bin(run)
    server = start_server(run)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    bridge = pidfile_pid(run)
    {_, 0} = System.cmd("kill", ["-KILL", bridge])
    poll(fn -> Daemon.probe(run) == :down end)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    assert Daemon.procs(run) |> Enum.member?(server)
    assert File.exists?("/proc/#{server}")
    assert pidfile_pid(run) != bridge
  end

  test "a live bridge whose server exited (main socket refuses) is relaunched", %{run: run} do
    bin = fake_bin(run)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    bridge = pidfile_pid(run)
    # the server idled out: its socket file stays, nobody listens
    {:ok, l} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, Daemon.paths(run).main}, active: false])
    :gen_tcp.close(l)
    assert Daemon.probe(run) == :up
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin, term_ms: 300) == {:ok, :launched}
    poll(fn -> not File.exists?("/proc/#{bridge}") end)
    assert File.read!(Path.join(run, "launches")) == "launch\nlaunch\n"
  end

  test "a bridge that never started a server (no main socket) is reused while young, relaunched after the grace",
       %{run: run} do
    bin = fake_bin(run)
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
    bridge = pidfile_pid(run)
    refute File.exists?(Daemon.paths(run).main)
    # young: its server may still be starting
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :reused}
    # launched a minute ago and still no server (its eager start failed): an orphan that closes every client
    File.touch!(Daemon.paths(run).pid, System.os_time(:second) - 60)
    # unless it is mid-reload (the reload removes the socket until the new server binds)
    File.write!(Path.join(run, "jcode.reload"), "{}")
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :reused}
    File.rm!(Path.join(run, "jcode.reload"))
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin, term_ms: 300) == {:ok, :launched}
    poll(fn -> not File.exists?("/proc/#{bridge}") end)
    assert pidfile_pid(run) != bridge
    assert File.read!(Path.join(run, "launches")) == "launch\nlaunch\n"
  end

  test "a failing launch command is an error, not a MatchError", %{run: run} do
    assert {:error, {:launch_failed, _}} =
             Daemon.ensure(run: run, home: run, jcode_bin: "/bin/true", cwd: Path.join(run, "missing-dir"))
  end

  test "a fresh lease held by another live OS process blocks; a stale one is taken over", %{run: run} do
    port = Port.open({:spawn_executable, System.find_executable("sleep")}, args: ["600"])
    {:os_pid, os} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{os}"]) end)
    {:ok, st} = Daemon.start_time(os)
    lease = Daemon.lease_path(run)
    File.write!(lease, "#{os} #{st} #{System.os_time(:millisecond)}\n")
    up = fn _, _ -> :up end
    assert Daemon.ensure(run: run, probe_fun: up, lease_wait_ms: 200) == {:error, :locked}
    File.write!(lease, "#{os} #{st} #{System.os_time(:millisecond) - 600_000}\n")
    assert Daemon.ensure(run: run, probe_fun: up, lease_wait_ms: 200) == {:ok, :reused}
    refute File.exists?(lease)
  end

  test "launch_guard wraps a launch (finding 3), a reused daemon never calls it", %{run: run} do
    me = self()

    guard = fn launch ->
      send(me, {:guarded, is_function(launch, 0)})
      {:error, {:guard, :starting}}
    end

    down = fn _, _ -> :down end

    assert Daemon.ensure(run: run, jcode_bin: "/bin/false", probe_fun: down, launch_guard: guard) ==
             {:error, {:guard, :starting}}

    assert_received {:guarded, true}
    # the refused launch did not run: nothing was spawned in the run dir
    refute File.exists?(Daemon.paths(run).pid)

    up = fn _, _ -> :up end
    assert Daemon.ensure(run: run, probe_fun: up, launch_guard: guard) == {:ok, :reused}
    refute_received {:guarded, _}
  end
end
