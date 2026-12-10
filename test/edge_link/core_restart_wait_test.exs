defmodule Polianka.EdgeLink.CoreRestartWaitTest do
  @moduledoc """
  The named `EdgeLink.Core` is supervised one_for_one and permanent. A call that lands while it is between its exit
  and its restart gets `{:error, {:down, :noproc}}` at once, counted as `edge_core_noproc`; a call after the restart
  is answered. Both are checked with the core stopped and killed under its own supervisor.
  """
  use ExUnit.Case, async: false
  alias Polianka.Counters
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @core :core_restart_test_core

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_core_restart")
    store = :core_restart_test_store

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    {:ok, sup} = Supervisor.start_link([{Core, name: @core, store: store}], strategy: :one_for_one)
    on_exit(fn -> File.rm_rf(dir) end)
    %{sup: sup}
  end

  test "a call made while the core is down fails at once as noproc and is counted", %{sup: sup} do
    :ok = Supervisor.terminate_child(sup, Core)
    refute Process.whereis(@core)
    before = Counters.count(:edge_core_noproc)

    assert Core.command_status("restart-window-key", @core) == {:error, {:down, :noproc}}
    assert Counters.count(:edge_core_noproc) == before + 1

    {:ok, _} = Supervisor.restart_child(sup, Core)
    assert Core.command_status("restart-window-key", @core) == nil
  end

  test "a killed core is restarted by its supervisor and the next call is answered", %{sup: sup} do
    pid = Process.whereis(@core)
    assert is_pid(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    wait_until(fn -> is_pid(Process.whereis(@core)) and Process.whereis(@core) != pid end)
    assert Core.command_status("killed-key", @core) == nil
    assert Process.alive?(sup)
  end

  defp wait_until(fun, left \\ 200) do
    cond do
      fun.() ->
        :ok

      left == 0 ->
        flunk("the core was not restarted in time")

      true ->
        Process.sleep(10)
        wait_until(fun, left - 1)
    end
  end
end
