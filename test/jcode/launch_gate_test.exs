defmodule Polianka.Jcode.LaunchGateTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.LaunchGate

  setup do
    name = :"gate_#{System.unique_integer([:positive])}"
    {:ok, _} = LaunchGate.start_link(name: name, slots: 2)
    %{gate: name}
  end

  test "at most `slots` funs run at once and all of them finish", %{gate: gate} do
    {:ok, counter} = Agent.start_link(fn -> {0, 0} end)

    tasks =
      for i <- 1..8 do
        Task.async(fn ->
          LaunchGate.run(
            fn ->
              Agent.update(counter, fn {cur, max} -> {cur + 1, max(max, cur + 1)} end)
              Process.sleep(30)
              Agent.update(counter, fn {cur, max} -> {cur - 1, max} end)
              i
            end,
            gate
          )
        end)
      end

    assert Enum.sort(Task.await_many(tasks, 5_000)) == Enum.to_list(1..8)
    assert {0, max} = Agent.get(counter, & &1)
    assert max == 2
    assert %{held: 0, queued: 0} = LaunchGate.state(gate)
  end

  test "a crashing holder frees its slot, a dead waiter leaves the queue", %{gate: gate} do
    hold = fn -> LaunchGate.run(fn -> Process.sleep(:infinity) end, gate) end
    h1 = spawn(hold)
    h2 = spawn(hold)
    Process.sleep(50)
    assert %{held: 2, queued: 0} = LaunchGate.state(gate)

    waiter = spawn(fn -> LaunchGate.run(fn -> :ok end, gate) end)
    Process.sleep(50)
    assert %{held: 2, queued: 1} = LaunchGate.state(gate)

    Process.exit(waiter, :kill)
    Process.sleep(50)
    assert %{queued: 0} = LaunchGate.state(gate)

    me = self()
    spawn(fn -> send(me, {:ran, LaunchGate.run(fn -> :late end, gate)}) end)
    Process.sleep(50)
    refute_received {:ran, _}
    Process.exit(h1, :kill)
    assert_receive {:ran, :late}, 1_000
    Process.exit(h2, :kill)
  end

  test "an exception inside the fun still releases the slot", %{gate: gate} do
    for _ <- 1..4, do: assert_raise(RuntimeError, fn -> LaunchGate.run(fn -> raise "boom" end, gate) end)
    assert %{held: 0, queued: 0} = LaunchGate.state(gate)
  end

  test "without a gate process the fun runs directly" do
    assert LaunchGate.run(fn -> :direct end, :no_such_gate) == :direct
  end
end
