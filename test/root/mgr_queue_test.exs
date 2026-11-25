defmodule Polianka.Root.MgrQueueTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.MgrQueue

  @at "2026-01-01T00:00:00Z"
  @base 1_767_225_600_000

  defp it(key, needs \\ false), do: %{"key" => key, "kind" => "report", "at" => @at, "needs" => needs, "line" => "#{key} line"}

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

  test "restart: unconfirmed batches go out again once, in order" do
    {true, q} = MgrQueue.new() |> MgrQueue.add(it("a")) |> MgrQueue.flush(now: @base, id: "b1")
    q = MgrQueue.new(inflight: q.inflight) |> MgrQueue.start()
    assert q.inflight == []
    assert [%{"key" => "a"}] = q.pending
    assert {true, q} = MgrQueue.flush(q, now: @base + 1, id: "b2")
    assert [%{"id" => "b2"}] = q.inflight
  end

  test "sweep requeues in-flight batches older than redeliver_ms and sends them" do
    {true, q} = MgrQueue.new(redeliver_ms: 1_000) |> MgrQueue.add(it("a")) |> MgrQueue.flush(now: @base, id: "b1")
    assert {false, ^q} = MgrQueue.sweep(q, now: @base + 500)
    assert MgrQueue.next_sweep(q, @base) == @base + 1_001
    {sent, q} = MgrQueue.sweep(q, now: @base + 2_000, id: "b2")
    assert sent
    assert [%{"id" => "b2"}] = q.inflight
  end

  test "unsend (turn_failed requeue) puts items back, newer same-key items win" do
    {true, q} = MgrQueue.new() |> MgrQueue.add(it("a")) |> MgrQueue.flush(now: @base, id: "b1")
    q = MgrQueue.add(q, Map.put(it("a"), "line", "newer"))
    assert {true, q} = MgrQueue.unsend(q, "b1")
    assert [%{"line" => "newer"}] = q.pending
    assert q.inflight == []
    assert {false, _} = MgrQueue.unsend(q, "b1")
  end

  test "not ready: nothing flushes; confirm removes the batch" do
    q = MgrQueue.new() |> MgrQueue.add(it("a"))
    assert {false, ^q} = MgrQueue.flush(q, now: @base, ready: false)
    {true, q} = MgrQueue.flush(q, now: @base, id: "b1")
    assert {true, %{inflight: []}} = MgrQueue.confirm(q, "b1")
  end
end
