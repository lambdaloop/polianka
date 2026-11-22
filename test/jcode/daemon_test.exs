defmodule Polianka.Jcode.DaemonTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Daemon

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
    probe = fn _, _ -> :counters.add(n, 1, 1); :unknown end
    assert Daemon.ensure(run: run, jcode_bin: "/bin/false", retry_ms: 10, probe_fun: probe) == {:error, :daemon_unresponsive}
    assert :counters.get(n, 1) == 3
    refute File.exists?(Path.join(run, "launches"))
  end

  test "a bare pid only counts when it is this run's bridge", %{run: run} do
    File.write!(Daemon.paths(run).pid, "#{System.pid()}\n")
    refute Daemon.bridge_running?(run)
  end

  test "concurrent ensure calls launch exactly once", %{run: run} do
    bin = fake_bin(run)
    res = 1..4 |> Enum.map(fn _ -> Task.async(fn -> Daemon.ensure(run: run, home: run, jcode_bin: bin) end) end)
               |> Enum.map(&Task.await(&1, 40_000))
    assert Enum.sort(res) == [{:ok, :launched}, {:ok, :reused}, {:ok, :reused}, {:ok, :reused}]
    assert File.read!(Path.join(run, "launches")) == "launch\n"
    assert Daemon.bridge_running?(run)
  end

  test "when only the bridge died the live server is kept", %{run: run} do
    bin = fake_bin(run)
    main = Daemon.paths(run).main
    {_, 0} = System.cmd("sh", ["-c", "JCODE_RUNTIME_DIR=#{run} setsid -f python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' #{main} </dev/null >/dev/null 2>&1"])
    Enum.find_value(1..50, fn _ -> File.exists?(main) || (Process.sleep(50); nil) end)
    [server] = Daemon.procs(run)
    assert Daemon.probe(run) == :down
    assert Daemon.ensure(run: run, home: run, jcode_bin: bin) == {:ok, :launched}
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
    sys = %{"JCODE_STATE_DIR" => "/other/state", "JCODE_DEBUG_CONTROL" => "1",
            "JCODE_OPENAI_COMPAT_API_BASE" => "http://127.0.0.1:1/v1", "PATH" => "/bin"}
    assert Polianka.Jcode.Daemon.inherited_jcode_vars(env, sys) == ["JCODE_DEBUG_CONTROL"]
  end
end
