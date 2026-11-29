defmodule Polianka.Projection.SubagentReconcileTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, payload, ts, rowid),
    do: %{"type" => type, "node" => "s1", "topic" => "t1", "ts" => ts, "rowid" => rowid, "payload" => payload}

  defp up(id, at, rowid),
    do: ev("subagent.updated", %{"id" => id, "name" => id, "status" => "running", "at" => at}, at, rowid)

  test "reconcile cancels live bg/swarm rows the host no longer runs, keeps newer and listed ones" do
    st =
      [
        up("bg:a", "2026-11-22T01:00:00Z", 1),
        up("swarm:b", "2026-11-22T01:00:00Z", 2),
        up("swarm:c", "2026-11-22T01:00:00Z", 3),
        up("bg:late", "2026-11-22T03:00:00Z", 4),
        up("rlm:x", "2026-11-22T01:00:00Z", 5),
        ev("subagent.reconcile", %{"live" => ["swarm:c"], "at" => "2026-11-22T02:00:00Z"}, "2026-11-22T02:00:00Z", 6)
      ]
      |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1))

    status = Map.new(Projection.rows(st, "subagents"), &{&1["id"], &1["status"]})
    assert status["bg:a"] == "cancelled"
    assert status["swarm:b"] == "cancelled"
    assert status["swarm:c"] == "running"
    assert status["bg:late"] == "running"
    assert status["rlm:x"] == "running"
  end

  test "B238: a reconcile event with no time changes nothing (no wall clock in the reducer)" do
    bare = %{"type" => "subagent.reconcile", "node" => "s1", "topic" => "t1", "payload" => %{"live" => []}}

    st =
      [up("bg:a", "2026-11-22T01:00:00Z", 1), bare]
      |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1))

    assert [%{"status" => "running"}] = Projection.rows(st, "subagents")
  end
end
