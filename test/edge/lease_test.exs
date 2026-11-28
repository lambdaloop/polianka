defmodule Polianka.Edge.Runtime.LeaseTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.{Lease, Mirror}

  setup do
    tab = :ets.new(:lease_test, [:set, :public])
    %{st: %{topic: "t1", mirror: tab}}
  end

  test "the lease length comes from config and is positive" do
    assert is_integer(Lease.ttl_ms()) and Lease.ttl_ms() > 0
  end

  test "attach reports whether the lease was already held", %{st: st} do
    refute Lease.attached?(st)
    assert {false, st} = Lease.attach(st)
    assert Lease.attached?(st)
    assert {true, _} = Lease.attach(st)
  end

  test "a lapsed lease is not attached and a cleared one is not either", %{st: st} do
    :ets.insert(st.mirror, {{:root_lease, "t1"}, System.monotonic_time(:millisecond) - 1})
    refute Lease.attached?(st)
    {_, st} = Lease.attach(st)
    refute st |> Lease.clear() |> Lease.attached?()
  end

  test "a lease belongs to its topic", %{st: st} do
    {_, st} = Lease.attach(st)
    assert Lease.attached?(st, "t1")
    refute Lease.attached?(st, "t2")
  end

  test "a node-level state (no mirror key) reads the lease through its instance's table" do
    inst = :"lease_test_#{System.unique_integer([:positive])}"
    :ets.new(Mirror.mirror_table(inst), [:named_table, :public, :set])
    {false, st} = Lease.attach(%{topic: "t1", inst: inst})
    assert Lease.attached?(%{inst: inst}, "t1")
    refute Lease.attached?(%{inst: inst}, "t2")
    refute st |> Lease.clear() |> Lease.attached?()
  end

  test "a state with no table is never attached and attach does not raise" do
    refute Lease.attached?(%{topic: "t1"})
    assert {false, _} = Lease.attach(%{topic: "t1"})
  end

  test "the refusal says the topic is not running" do
    assert Lease.not_running() =~ "topic not running"
  end
end
