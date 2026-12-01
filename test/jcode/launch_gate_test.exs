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
    assert LaunchGate.run_timed(fn -> :direct end, :no_such_gate, :relaunch) == {0, :direct}
  end

  test "the relaunch cap comes from launch_relaunch_slots and never exceeds the slot count" do
    Polianka.Config.put_test(:launch_relaunch_slots, 2)
    gate = :"gate_#{System.unique_integer([:positive])}"
    {:ok, _} = LaunchGate.start_link(name: gate, slots: 3)
    assert %{relaunch_slots: 2} = LaunchGate.state(gate)

    small = :"gate_#{System.unique_integer([:positive])}"
    {:ok, _} = LaunchGate.start_link(name: small, slots: 1)
    assert %{relaunch_slots: 1} = LaunchGate.state(small)
  end

  test "a new session start gets the next slot before queued relaunches, and relaunches hold at most relaunch_slots" do
    gate = :"gate_#{System.unique_integer([:positive])}"
    {:ok, _} = LaunchGate.start_link(name: gate, slots: 3, relaunch_slots: 2)
    me = self()

    hold = fn kind, tag ->
      spawn(fn ->
        LaunchGate.run(
          fn ->
            send(me, {:in, tag})
            receive do: (:go -> :ok)
          end,
          gate,
          kind
        )
      end)
    end

    # a wave of relaunches: only 2 run, the third slot stays free for a start (each holder is in the gate
    # before the next is spawned, so the arrival order is the spawn order)
    rs =
      for i <- 1..4 do
        pid = hold.(:relaunch, {:r, i})
        Polianka.TestWait.until(fn -> gate_count(gate, :relaunch) == i end)
        {i, pid}
      end

    for i <- 1..2, do: assert_receive({:in, {:r, ^i}}, 1_000)
    refute_receive {:in, {:r, _}}, 100
    assert %{held: 2, relaunches: 2, relaunches_queued: 2} = LaunchGate.state(gate)

    # a start arriving after them runs at once
    s1 = hold.(:start, :s1)
    assert_receive {:in, :s1}, 1_000
    assert %{held: 3, starts_queued: 0} = LaunchGate.state(gate)

    # all slots full: a later start still goes before the older relaunches
    s2 = hold.(:start, :s2)
    Polianka.TestWait.until(fn -> match?(%{starts_queued: 1, relaunches_queued: 2}, LaunchGate.state(gate)) end)
    {1, r1} = List.keyfind(rs, 1, 0)
    send(r1, :go)
    assert_receive {:in, :s2}, 1_000
    refute_receive {:in, {:r, _}}, 100

    # a freed relaunch slot goes to the next relaunch
    {2, r2} = List.keyfind(rs, 2, 0)
    send(r2, :go)
    assert_receive {:in, {:r, 3}}, 1_000
    for pid <- [s1, s2 | Enum.map(rs, &elem(&1, 1))], do: Process.exit(pid, :kill)
  end

  # relaunches holding a slot plus relaunches waiting for one
  defp gate_count(gate, :relaunch) do
    st = LaunchGate.state(gate)
    st.relaunches + st.relaunches_queued
  end

  test "run_timed reports how long the caller waited for its slot", %{gate: gate} do
    me = self()

    held = fn ->
      send(me, :held)
      receive do: (:go -> :ok)
    end

    holders = for _ <- 1..2, do: spawn(fn -> LaunchGate.run(held, gate) end)

    for _ <- 1..2, do: assert_receive(:held, 1_000)
    t = Task.async(fn -> LaunchGate.run_timed(fn -> :ran end, gate, :relaunch) end)
    Polianka.TestWait.until(fn -> LaunchGate.state(gate).queued == 1 end)
    Process.sleep(100)
    send(hd(holders), :go)
    assert {waited, :ran} = Task.await(t, 2_000)
    assert waited >= 100
    send(List.last(holders), :go)
  end

  test "code_change: a v2 state (one queue, held mon => pid) keeps its holders and waiters as starts" do
    mon = make_ref()
    q = :queue.from_list([{make_ref(), {self(), make_ref()}}])
    v2 = %LaunchGate.State{slots: 16, q: q, vsn: 2, held: %{mon => self()}} |> Map.drop([:rq, :relaunch_slots])

    assert {:ok, %LaunchGate.State{vsn: 3, slots: 16, q: ^q, relaunch_slots: 4} = st} =
             LaunchGate.code_change(2, v2, [])

    assert st.held == %{mon => {self(), :start}}
    assert :queue.is_empty(st.rq)
    # v1: the same as a bare map
    assert {:ok, %LaunchGate.State{slots: 2, relaunch_slots: 2}} =
             LaunchGate.code_change(1, %{slots: 2, held: %{}, q: :queue.new()}, [])
  end

  test "a waiter gets {:error, :gate_busy} after its timeout and leaves the queue", %{gate: gate} do
    me = self()

    held = fn ->
      send(me, :held)
      receive(do: (:go -> :ok))
    end

    holders = for _ <- 1..2, do: spawn(fn -> LaunchGate.run(held, gate) end)
    for _ <- 1..2, do: assert_receive(:held, 1_000)

    assert {waited, {:error, :gate_busy}} = LaunchGate.run_timed(fn -> flunk("must not run") end, gate, :start, 150)
    assert waited >= 150
    assert %{held: 2, queued: 0} = LaunchGate.state(gate)

    # a later waiter still gets a freed slot (no stale entry for the timed-out one)
    t = Task.async(fn -> LaunchGate.run_timed(fn -> :ran end, gate, :start, 5_000) end)
    Polianka.TestWait.until(fn -> LaunchGate.state(gate).queued == 1 end)
    send(hd(holders), :go)
    assert {_, :ran} = Task.await(t, 2_000)
    send(List.last(holders), :go)
  end

  test "a granted waiter is not expired by its timer", %{gate: gate} do
    assert {_, :ok} = LaunchGate.run_timed(fn -> :ok end, gate, :start, 50)
    Process.sleep(120)
    assert %{held: 0, queued: 0} = LaunchGate.state(gate)
  end
end
