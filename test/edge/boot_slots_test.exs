defmodule Polianka.Edge.Runtime.BootSlotsTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.BootSlots

  setup do
    %{tab: :ets.new(:boot_slots_test, [:set, :public])}
  end

  # a topic edge stand-in: its own process takes a slot and then waits until it is killed
  defp holder(tab, topic) do
    parent = self()

    pid =
      spawn(fn ->
        send(parent, {:acquired, topic, BootSlots.acquire(%{topic: topic, mirror: tab})})
        Process.sleep(:infinity)
      end)

    assert_receive {:acquired, ^topic, :ok}
    pid
  end

  test "the node takes at most cap/0 topic roots at once", %{tab: tab} do
    pids = for n <- 1..BootSlots.cap(), do: holder(tab, "t#{n}")
    assert BootSlots.acquire(%{topic: "x", mirror: tab}) == :full
    Enum.each(pids, &Process.exit(&1, :kill))
  end

  test "a holder that died gives its slot back", %{tab: tab} do
    [first | _] = for n <- 1..BootSlots.cap(), do: holder(tab, "t#{n}")
    assert BootSlots.acquire(%{topic: "x", mirror: tab}) == :full

    ref = Process.monitor(first)
    Process.exit(first, :kill)
    assert_receive {:DOWN, ^ref, :process, ^first, _}

    assert BootSlots.acquire(%{topic: "x", mirror: tab}) == :ok
  end

  test "release frees the caller's slot and acquire is idempotent for one topic", %{tab: tab} do
    st = %{topic: "me", mirror: tab}
    assert BootSlots.acquire(st) == :ok
    assert BootSlots.acquire(st) == :ok
    BootSlots.release(st)
    pids = for n <- 1..BootSlots.cap(), do: holder(tab, "h#{n}")
    assert BootSlots.acquire(st) == :full
    Enum.each(pids, &Process.exit(&1, :kill))
  end

  test "a state without a mirror table never waits" do
    assert BootSlots.acquire(%{topic: "t", mirror: nil}) == :ok
    assert BootSlots.release(%{topic: "t", mirror: nil}) == :ok
  end
end
