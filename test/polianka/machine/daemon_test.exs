defmodule Polianka.Machine.DaemonTest do
  @moduledoc "Session daemon guards (records lane A, Q3): SingleDaemon, StartOnlyLeased, CrashLoopBounded, QuarantineCleared, NoKillMidTool."
  use ExUnit.Case, async: true

  alias Polianka.Machine.Daemon
  alias Polianka.TestWait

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

  # a start fun that reports in and waits for :go (the reservation stays held meanwhile)
  defp hold(me, tag, result \\ :ok) do
    fn ->
      send(me, {:in_start, tag, self()})
      receive(do: (:go -> result))
    end
  end

  test "finding 1: the launch a records request submitted joins its reservation and owns the outcome", c do
    me = self()
    submit = Task.async(fn -> Daemon.start_session("s1", server: c.d, submit: true, start: hold(me, :submit)) end)
    assert_receive {:in_start, :submit, sp}

    # a plain second start is still refused, the request's own launch joins, once
    assert {:error, :starting} = Daemon.start_session("s1", server: c.d, start: fn -> flunk("second start") end)

    launch =
      Task.async(fn ->
        Daemon.start_session("s1", server: c.d, join: true, start: hold(me, :launch, {:error, "boom"}))
      end)

    assert_receive {:in_start, :launch, lp}
    assert {:error, :starting} = Daemon.start_session("s1", server: c.d, join: true, start: fn -> flunk("third") end)

    # the submit's success report is dropped, the launch's failure counts
    send(sp, :go)
    assert :ok = Task.await(submit)
    assert Daemon.info(c.d)["s1"].state == :starting
    send(lp, :go)
    assert {:error, {:failed, "boom"}} = Task.await(launch)
    assert %{state: :down, fails: 1} = Daemon.info(c.d)["s1"]
  end

  test "finding 1: a launch after its submit already reported joins the running reservation", c do
    :ok = Daemon.start_session("s1", server: c.d, submit: true, start: fn -> {:ok, %{}} end)
    assert :ok = Daemon.start_session("s1", server: c.d, join: true, start: fn -> {:ok, "/cwd"} end)
    # joined once: the next launch is refused (SingleDaemon)
    assert {:error, :running} = Daemon.start_session("s1", server: c.d, join: true, start: fn -> flunk("again") end)
  end

  test "finding 3: a session's own launch claims its start once, a relaunch does not", c do
    assert Daemon.claim("s1", c.d) == nil
    :ok = Daemon.start_session("s1", server: c.d, start: fn -> :ok end)
    assert Daemon.claim("s1", c.d) == :claimed
    assert Daemon.claim("s1", c.d) == :running

    # a submit nobody joined yet is not the session's start
    :ok = Daemon.start_session("s2", server: c.d, submit: true, start: fn -> :ok end)
    assert Daemon.claim("s2", c.d) == :running
  end

  test "finding 4: the guard learns a watched session's end when it happens", c do
    sup = spawn(fn -> receive(do: (:stop -> :ok)) end)
    :ok = Daemon.start_session("s1", server: c.d, start: fn -> :ok end, watch: fn -> sup end)
    assert Daemon.running?("s1", c.d)
    send(sup, :stop)
    TestWait.until(fn -> not Daemon.running?("s1", c.d) end)
    # an exit is not a failed start, and the next start is allowed
    assert %{state: :down, fails: 0} = Daemon.info(c.d)["s1"]
    assert :ok = Daemon.start_session("s1", server: c.d, start: fn -> :ok end)
  end

  test "code_change fills vsn 0 entries, and vsn 0 callers still get their replies", c do
    old = %{qmax: 2, s: %{"s1" => %{state: :running, fails: 0, why: nil, release: nil, mon: nil}}}
    assert {:ok, %{s: %{"s1" => e}}} = Daemon.code_change(0, old, [])
    assert %{state: :running, token: nil, joinable: false, claimed: false, watch: nil} = e

    assert :ok = GenServer.call(c.d, {:reserve, "s3", nil})
    assert :ok = GenServer.call(c.d, {:started, "s3", true, nil})
    assert Daemon.info(c.d)["s3"].state == :running
  end
end
