defmodule Polianka.Machine.DaemonTest do
  @moduledoc "Session daemon guards (records lane A, Q3): SingleDaemon, StartOnlyLeased, CrashLoopBounded, QuarantineCleared, NoKillMidTool."
  use ExUnit.Case, async: true

  alias Polianka.Machine.Daemon

  # the test's own name is a unique atom already, no atom is built at runtime
  setup %{test: name} do
    start_supervised!({Daemon, name: name})
    %{d: name}
  end

  test "StartOnlyLeased: no lease, no start", c do
    me = self()

    assert {:error, :no_lease} =
             Daemon.start_session("s1", server: c.d, lease?: fn -> false end, start: fn -> send(me, :started) end)

    refute_received :started
  end

  test "SingleDaemon: a second start while one is in flight or running is refused", c do
    me = self()

    task =
      Task.async(fn ->
        Daemon.start_session("s1",
          server: c.d,
          start: fn ->
            send(me, :in_start)
            receive(do: (:go -> :ok))
          end
        )
      end)

    assert_receive :in_start
    assert {:error, :starting} = Daemon.start_session("s1", server: c.d, start: fn -> flunk("second start") end)
    send(task.pid, :go)
    assert :ok = Task.await(task)
    assert {:error, :running} = Daemon.start_session("s1", server: c.d, start: fn -> flunk("second start") end)
    assert Daemon.running?("s1", c.d)
  end

  test "CrashLoopBounded and QuarantineCleared: quarantined after 2 failed starts until a new release", c do
    bad = fn -> {:error, "exit 7: node did not come up"} end
    assert {:error, {:failed, _}} = Daemon.start_session("s1", server: c.d, release: "v1", start: bad)
    assert {:error, {:failed, _}} = Daemon.start_session("s1", server: c.d, release: "v1", start: bad)

    assert {:error, {:quarantined, "exit 7: node did not come up"}} =
             Daemon.start_session("s1", server: c.d, release: "v1", start: fn -> flunk("third start") end)

    assert :ok = Daemon.start_session("s1", server: c.d, release: "v2", start: fn -> :ok end)
  end

  test "a starter that dies mid-start leaves no expectation and counts as a failure", c do
    {pid, ref} = spawn_monitor(fn -> Daemon.start_session("s1", server: c.d, start: fn -> exit(:boom) end) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    # exit inside start is caught: the start failed, the session is not stuck in :starting
    refute Daemon.running?("s1", c.d)

    {pid, ref} =
      spawn_monitor(fn -> Daemon.start_session("s2", server: c.d, start: fn -> Process.exit(self(), :kill) end) end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    Process.sleep(20)
    refute Daemon.running?("s2", c.d)
    assert Daemon.info(c.d)["s2"].fails == 1
  end

  test "NoKillMidTool: stop refused while busy, done when idle", c do
    :ok = Daemon.start_session("s1", server: c.d, start: fn -> :ok end)

    assert {:error, :busy} =
             Daemon.stop_session("s1", "closed",
               server: c.d,
               busy?: fn -> true end,
               stop: fn -> flunk("killed mid tool") end
             )

    assert :ok = Daemon.stop_session("s1", "closed", server: c.d, busy?: fn -> false end, stop: fn -> :ok end)
    refute Daemon.running?("s1", c.d)
  end
end
