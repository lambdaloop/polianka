defmodule Polianka.Root.StaleSweepTest do
  @moduledoc "Step 31 item 4: the stale-release sweep keeps one context probe in flight and applies answers in order."
  use ExUnit.Case, async: false
  alias Polianka.Root.Server

  setup_all do
    unless Process.whereis(Polianka.Registry), do: start_supervised!({Registry, keys: :unique, name: Polianka.Registry})

    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    :ok
  end

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    dir = Path.join(System.tmp_dir!(), "root-stale-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp start(dir, extra) do
    {:ok, pid} =
      Server.start_link(
        Keyword.merge([topic: "t-stale", root_sid: "mgr", dir: dir, sweep_ms: 3_600_000, group_wait_ms: 0], extra)
      )

    Process.unlink(pid)
    pid
  end

  test "a sweep does not start another probe while one is still waiting on the edge", %{dir: dir} do
    me = self()
    n = :counters.new(1, [])

    live = fn ->
      :counters.add(n, 1, 1)
      send(me, {:probing, self()})

      receive do
        :go -> "B"
      end
    end

    s = start(dir, release: %{mine: "A", live: live, relaunch: fn _ -> :ok end}, sweep_ms: 30)
    assert_receive {:probing, probe}, 2_000
    # many sweep periods pass while the first probe hangs
    Process.sleep(400)
    assert :counters.get(n, 1) == 1
    send(probe, :go)
    GenServer.stop(s)
  end

  test "a probe that crashed does not wedge the sweep: the next one runs", %{dir: dir} do
    me = self()
    n = :counters.new(1, [])

    gate = fn ->
      case :counters.get(n, 1) do
        0 ->
          :counters.add(n, 1, 1)
          raise "edge gone"

        _ ->
          send(me, :second_probe)
          %{idle: true, why: nil}
      end
    end

    s = start(dir, release: %{mine: "A", live: fn -> "B" end, gate: gate, relaunch: fn _ -> :ok end}, sweep_ms: 30)
    assert_receive :second_probe, 2_000
    assert Process.alive?(s)
    GenServer.stop(s)
  end

  test "an answer older than the one already applied cannot move the watch back", %{dir: dir} do
    s = start(dir, release: %{mine: "A", live: fn -> nil end, relaunch: fn _ -> :ok end}, now: fn -> 1_000 end)
    Process.sleep(100)
    send(s, {:stale_ctx, %{now: 5_000, live: "B", auto: false, gate: %{idle: true, why: nil}}})
    assert %{seen_live: "B", seen_at: 5_000} = Server.state(s).watch
    send(s, {:stale_ctx, %{now: 2_000, live: "C", auto: false, gate: %{idle: true, why: nil}}})
    assert %{seen_live: "B", seen_at: 5_000} = Server.state(s).watch
    GenServer.stop(s)
  end
end
