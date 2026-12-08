defmodule Polianka.Session.Server.DaemonGuardTest do
  @moduledoc "Session daemon (re)launches through the start guard (records lane A SingleDaemon, findings 3 and 4)."
  use ExUnit.Case, async: true

  alias Polianka.Machine.Daemon
  alias Polianka.Session.Server.DaemonGuard

  setup %{test: name} do
    start_supervised!({Daemon, name: name})
    %{g: name}
  end

  # a fake ensure that finds no live daemon and launches through the guard it was given
  defp launching(me, result \\ {:ok, :launched}) do
    fn opts ->
      opts[:launch_guard].(fn ->
        send(me, :launched)
        result
      end)
    end
  end

  test "no guard: the ensure runs as before, without a launch guard" do
    assert DaemonGuard.ensure("s1", [run: "/r"], nil, fn opts -> {:seen, opts} end) == {:seen, [run: "/r"]}
  end

  test "the launch of the start the runtime reserved claims it and launches, the guard state unchanged", c do
    :ok = Daemon.start_session("s1", server: c.g, start: fn -> :ok end)
    assert {:ok, :launched} = DaemonGuard.ensure("s1", [], c.g, launching(self()))
    assert_received :launched
    assert %{state: :running, claimed: true, fails: 0} = Daemon.info(c.g)["s1"]
  end

  test "a relaunch takes its own expectation, counted and quarantined like any start", c do
    :ok = Daemon.start_session("s1", server: c.g, release: nil, start: fn -> :ok end)
    :claimed = Daemon.claim("s1", c.g)

    # the daemon died, the session relaunches it: allowed (the probe found it gone), and it fails twice
    bad = launching(self(), {:error, :exit_7})
    assert {:error, :exit_7} = DaemonGuard.ensure("s1", [], c.g, bad)
    assert {:error, :exit_7} = DaemonGuard.ensure("s1", [], c.g, bad)
    assert_received :launched
    assert_received :launched

    # quarantined: the third relaunch is refused without launching
    assert {:error, {:guard, {:quarantined, _}}} = DaemonGuard.ensure("s1", [], c.g, launching(self()))
    refute_received :launched
  end

  test "a relaunch replaces a daemon found gone even mid-start, the stale starter's report is dropped", c do
    me = self()

    holder =
      Task.async(fn ->
        hold = fn ->
          send(me, {:holding, self()})
          receive(do: (:go -> :ok))
        end

        Daemon.start_session("s1", server: c.g, start: hold)
      end)

    assert_receive {:holding, hp}
    # claim is taken by the holder's own launch first
    :claimed = Daemon.claim("s1", c.g)
    # its daemon died (the probe found it gone under the run dir lock): the relaunch marks it down and takes a
    # fresh expectation
    assert {:ok, :launched} = DaemonGuard.ensure("s1", [], c.g, launching(me))
    send(hp, :go)
    Task.await(holder)
    assert Daemon.running?("s1", c.g)
  end

  test "finding 4: a daemon found gone without a launch is reported to the guard", c do
    :ok = Daemon.start_session("s1", server: c.g, start: fn -> :ok end)
    assert {:error, :daemon_down} = DaemonGuard.ensure("s1", [launch: false], c.g, fn _ -> {:error, :daemon_down} end)
    assert %{state: :down, fails: 0} = Daemon.info(c.g)["s1"]
  end

  test "a guard that is not running: the launch runs unguarded" do
    assert {:ok, :launched} = DaemonGuard.ensure("s1", [], :no_such_guard, launching(self()))
    assert_received :launched
  end
end
