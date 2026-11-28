defmodule Polianka.Topic.OpsTest do
  use ExUnit.Case, async: true

  alias Polianka.Topic.Ops

  defp ev(seq, from, to, undo_of \\ nil) do
    payload = if undo_of, do: %{"from" => from, "to" => to, "undo_of" => undo_of}, else: %{"from" => from, "to" => to}
    %{"type" => "topic.renamed", "seq" => seq, "payload" => payload}
  end

  test "no rename means nothing to undo" do
    assert Ops.rename_undo_target([]) == nil
    assert {:error, :nothing_to_undo} = Ops.rename_undo_plan("t_x", "a", [])
  end

  test "the newest rename is the undo target" do
    events = [ev(1, "a", "b"), ev(2, "b", "c")]
    assert %{"seq" => 2} = Ops.rename_undo_target(events)

    assert {:ok, %{"op" => "rename_undo", "topic" => "t_x", "from" => "c", "to" => "b", "undo_of" => 2}} =
             Ops.rename_undo_plan("t_x", "c", events)
  end

  test "an undone rename is skipped and an undo is never a target" do
    # a->b (1), b->c (2), undo of 2 (3: c->b)
    events = [ev(1, "a", "b"), ev(2, "b", "c"), ev(3, "c", "b", 2)]
    assert %{"seq" => 1} = Ops.rename_undo_target(events)
    assert {:ok, %{"to" => "a", "undo_of" => 1}} = Ops.rename_undo_plan("t_x", "b", events)
  end

  test "nothing left once every rename is undone" do
    events = [ev(1, "a", "b"), ev(2, "b", "a", 1)]
    assert {:error, :nothing_to_undo} = Ops.rename_undo_plan("t_x", "a", events)
  end

  test "a name changed since the last rename is refused" do
    assert {:error, :name_changed} = Ops.rename_undo_plan("t_x", "zzz", [ev(1, "a", "b")])
  end

  test "the plan hash is deterministic and changes with the plan" do
    {:ok, plan} = Ops.rename_undo_plan("t_x", "b", [ev(1, "a", "b")])
    assert Ops.plan_hash(plan) == Ops.plan_hash(plan)
    assert byte_size(Ops.plan_hash(plan)) == 16
    refute Ops.plan_hash(plan) == Ops.plan_hash(%{plan | "to" => "other"})
  end
end
