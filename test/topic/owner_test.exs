defmodule Polianka.Topic.OwnerTest do
  # architecture B1: the owner predicate and the strict-start gate (flag strict_no_autostart)
  use ExUnit.Case, async: false
  alias Polianka.Topic.Owner

  @flag {Polianka.Flags, :strict_no_autostart}

  setup do
    topic = "owner_t#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :persistent_term.erase(@flag)
      Owner.forget(topic)
    end)

    %{topic: topic}
  end

  defp strict(topic), do: :persistent_term.put(@flag, %{default: false, topics: MapSet.new([topic])})

  test "a topic is local until marked, and local again once unmarked", %{topic: t} do
    assert Owner.local?(t)
    :ok = Owner.mark(t, :frozen)
    refute Owner.local?(t)
    assert Owner.marks()[t] == :frozen
    :ok = Owner.mark(t, :moved)
    refute Owner.local?(t)
    :ok = Owner.unmark(t)
    assert Owner.local?(t)
    assert :ok = Owner.unmark(t)
  end

  test "flag off: a start is allowed whatever the gate says", %{topic: t} do
    Owner.put_gate(t, fn -> false end)
    assert Owner.start_allowed?(t)
  end

  test "flag on: the gate decides, a topic with no gate is allowed, a broken gate is refused", %{topic: t} do
    strict(t)
    assert Owner.start_allowed?(t), "no gate registered yet: the legacy path decides"

    {:ok, held} = Agent.start_link(fn -> false end)
    Owner.put_gate(t, fn -> Agent.get(held, & &1) end)
    refute Owner.start_allowed?(t)
    Agent.update(held, fn _ -> true end)
    assert Owner.start_allowed?(t)

    Owner.forget(t)
    Owner.put_gate(t, fn -> raise "boom" end)
    refute Owner.start_allowed?(t)
  end

  test "a gate is kept once: a second put does not replace it", %{topic: t} do
    strict(t)
    Owner.put_gate(t, fn -> true end)
    Owner.put_gate(t, fn -> false end)
    assert Owner.start_allowed?(t)
  end

  test "a moved or frozen topic never starts, flag or not", %{topic: t} do
    Owner.mark(t, :moved)
    refute Owner.start_allowed?(t)
    assert Owner.start_allowed?(nil)
  end

  describe "the migration window record" do
    setup %{topic: t} do
      on_exit(fn -> Owner.thaw_all() end)
      %{topic: t}
    end

    test "freeze_all makes every topic non-local and frozen, thaw_all undoes it", %{topic: t} do
      assert Owner.window() == nil
      :ok = Owner.freeze_all(3, 1_700_000_000_000)
      assert %{epoch: 3, since_ms: 1_700_000_000_000, sealed: false} = Owner.window()
      refute Owner.local?(t)
      assert Owner.frozen?(t)
      assert Owner.writable?(t)
      assert Owner.not_local_text() =~ "migration window in progress since"
      :ok = Owner.seal_all()
      refute Owner.writable?(t)
      :ok = Owner.thaw_all()
      assert Owner.local?(t)
      assert Owner.writable?(t)
      assert Owner.not_local_text() == "topic is not on this node"
    end

    test "a marked topic is not writable, a sealed window with no window is a no-op", %{topic: t} do
      assert :ok = Owner.seal_all()
      :ok = Owner.mark(t, :moved)
      refute Owner.writable?(t)
    end
  end
end
