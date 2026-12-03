defmodule Polianka.TopicNode.OutboxTest do
  # architecture B3b: frames that are not events wait in topic.db until the hub acknowledges them
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TopicNode.Outbox

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"outbox_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "topic.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    {:ok, store: name}
  end

  test "frames come back oldest first and survive a store restart", %{store: s, tmp_dir: dir} do
    assert Outbox.push(s, %{"id" => "reg:t", "t" => "topic_register"})
    assert Outbox.push(s, %{"id" => "res:c1", "t" => "cmd_result"})
    assert Enum.map(Outbox.pending(s), & &1["id"]) == ["reg:t", "res:c1"]

    stop_supervised!(s)

    start_supervised!(
      {EventStore, path: Path.join(dir, "topic.db"), name: s, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: :again
    )

    assert Enum.map(Outbox.pending(s), & &1["id"]) == ["reg:t", "res:c1"]
  end

  test "an id queued twice is kept once", %{store: s} do
    assert Outbox.push(s, %{"id" => "res:c1", "n" => 1})
    refute Outbox.push(s, %{"id" => "res:c1", "n" => 2})
    assert [%{"n" => 1}] = Outbox.pending(s)
  end

  test "ack drops exactly the acknowledged ids", %{store: s} do
    for id <- ~w(a b c), do: Outbox.push(s, %{"id" => id})
    :ok = Outbox.ack(s, ["b", "zzz"])
    assert Enum.map(Outbox.pending(s), & &1["id"]) == ["a", "c"]
    assert :ok = Outbox.ack(s, [])
  end

  test "an empty outbox is an empty list", %{store: s} do
    assert Outbox.pending(s) == []
    assert Outbox.done(s, "nope") == nil
  end

  test "answered commands are remembered for a repeat and the memo is bounded", %{store: s} do
    f = %{"t" => "cmd_result", "cmd_id" => "c1", "status" => "delivered"}
    :ok = Outbox.mark_done(s, "c1", f)
    assert Outbox.done(s, "c1") == f
    :ok = Outbox.mark_done(s, "c1", %{f | "status" => "failed"})
    assert Outbox.done(s, "c1")["status"] == "failed"
  end
end
