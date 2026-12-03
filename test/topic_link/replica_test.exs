defmodule Polianka.TopicLink.ReplicaTest do
  # architecture B4: the hub applies a topic node's events with the node's own seq
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.TopicLink.Replica

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"replica_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "hub.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    {:ok, store: name}
  end

  defp ev(seq, topic \\ "r1"),
    do: %{
      "id" => "e#{topic}#{seq}",
      "topic" => topic,
      "seq" => seq,
      "node" => "n1",
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"i" => seq}
    }

  test "events keep the node's seq and move the position", %{store: s} do
    assert Replica.position(s, "r1") == 0
    assert {:ok, 3, 3} = Replica.apply(s, "r1", Enum.map(1..3, &ev/1))
    assert Replica.position(s, "r1") == 3
    assert {:ok, evs} = Reader.read(s, "r1", 0, 10)
    assert Enum.map(evs, & &1["seq"]) == [1, 2, 3]
  end

  test "a frame sent twice applies once and reports the same position", %{store: s} do
    assert {:ok, 2, 2} = Replica.apply(s, "r1", Enum.map(1..2, &ev/1))
    assert {:ok, 2, 0} = Replica.apply(s, "r1", Enum.map(1..2, &ev/1))
    assert {:ok, 3, 1} = Replica.apply(s, "r1", Enum.map(2..3, &ev/1))
    assert Replica.position(s, "r1") == 3
  end

  test "a frame that starts above the next seq is a gap and applies nothing", %{store: s} do
    assert {:ok, 2, 2} = Replica.apply(s, "r1", Enum.map(1..2, &ev/1))
    assert {:gap, 2} = Replica.apply(s, "r1", Enum.map(5..6, &ev/1))
    assert Replica.position(s, "r1") == 2
  end

  test "only the contiguous run is applied", %{store: s} do
    assert {:ok, 2, 2} = Replica.apply(s, "r1", [ev(1), ev(2), ev(4)])
    assert Replica.position(s, "r1") == 2
  end

  test "an event of another topic refuses the whole frame", %{store: s} do
    assert {:error, :wrong_topic} = Replica.apply(s, "r1", [ev(1), ev(2, "other")])
    assert Replica.position(s, "r1") == 0
    assert Replica.position(s, "other") == 0
  end

  test "rowid and enc fields of the node are dropped", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "r1", [Map.merge(ev(1), %{"rowid" => 99_999, "enc" => nil})])
    assert Replica.position(s, "r1") == 1
  end
end
