defmodule Polianka.Root.MgrQueueTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.MgrQueue

  @at "2026-01-01T00:00:00Z"
  @base 1_767_225_600_000

  defp it(key, needs \\ false),
    do: %{"key" => key, "kind" => "report", "at" => @at, "needs" => needs, "line" => "#{key} line"}

  test "grouping: a plain item waits the whole window, a needs item at most 10 s" do
    q = MgrQueue.new(group_wait_ms: 60_000) |> MgrQueue.add(it("a")) |> MgrQueue.add(it("b", true))
    assert MgrQueue.next_due(q, @base) == @base + 10_000
    assert {false, _} = MgrQueue.flush(q, now: @base + 9_999)
    assert {true, q2} = MgrQueue.flush(q, now: @base + 10_000)
    assert q2.pending == []
    assert [%{"items" => [_, _]}] = q2.inflight
  end

  test "a newer item with the same key replaces the older one" do
    q = MgrQueue.new() |> MgrQueue.add(it("a")) |> MgrQueue.add(Map.put(it("a"), "line", "new"))
    assert [%{"line" => "new"}] = q.pending
  end

  test "unsend (turn_failed requeue) puts items back, newer same-key items win" do
    {true, q} = MgrQueue.new() |> MgrQueue.add(it("a")) |> MgrQueue.flush(now: @base, id: "b1")
    q = MgrQueue.add(q, Map.put(it("a"), "line", "newer"))
    assert {true, q} = MgrQueue.unsend(q, "b1")
    assert [%{"line" => "newer"}] = q.pending
    assert q.inflight == []
    assert {false, _} = MgrQueue.unsend(q, "b1")
  end

  test "fail: the items are pending again once, a second failure drops the batch" do
    {true, q} = MgrQueue.new() |> MgrQueue.add(it("a")) |> MgrQueue.flush(now: @base, id: "b1")
    assert {:retry, q} = MgrQueue.fail(q, "b1")
    assert [%{"key" => "a", "failed" => true}] = q.pending
    assert q.inflight == []
    {true, q} = MgrQueue.flush(q, now: @base + 1, id: "b2")
    assert {:dead, q} = MgrQueue.fail(q, "b2")
    assert q.pending == [] and q.inflight == []
    assert {:dead, ^q} = MgrQueue.fail(q, "b2")
  end

  test "fail: a fresh item merged into a batch with a failed one is not lost" do
    {true, q} = MgrQueue.new() |> MgrQueue.add(it("a")) |> MgrQueue.flush(now: @base, id: "b1")
    {:retry, q} = MgrQueue.fail(q, "b1")
    q = MgrQueue.add(q, it("fresh"))
    {true, q} = MgrQueue.flush(q, now: @base + 1, id: "b2")
    assert {:retry, q} = MgrQueue.fail(q, "b2")
    assert [%{"key" => "fresh", "failed" => true}] = q.pending
    assert q.inflight == []
  end

  test "not ready: nothing flushes; confirm removes the batch" do
    q = MgrQueue.new() |> MgrQueue.add(it("a"))
    assert {false, ^q} = MgrQueue.flush(q, now: @base, ready: false)
    {true, q} = MgrQueue.flush(q, now: @base, id: "b1")
    assert {true, %{inflight: []}} = MgrQueue.confirm(q, "b1")
  end
end
