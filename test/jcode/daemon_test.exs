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

  test "an unresponsive but live daemon is never relaunched", %{run: run} do
    # a socket path that exists but is not a socket: connect fails with a non-refused error
    File.write!(Daemon.paths(run).api, "")
    me = System.pid()
    {:ok, st} = Daemon.start_time(me)
    File.write!(Daemon.paths(run).pid, "#{me} #{st}\n")
    probe = Daemon.probe(run)
    if probe == :unknown do
      assert Daemon.ensure(run: run, jcode_bin: "/bin/false", retry_ms: 10) == {:error, :daemon_unresponsive}
    else
      # this kernel reports ECONNREFUSED for a non-socket file: relaunch is then correct
      assert probe == :down
    end
  end
end
