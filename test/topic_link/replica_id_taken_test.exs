defmodule Polianka.TopicLink.ReplicaIdTakenTest do
  # A node event whose id the store already holds (another topic, or another seq) is refused before any event of the
  # run is written, so the replica never acks a seq it did not store.
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.TopicLink.Replica

  @moduletag :tmp_dir
  @taken "steer-26627:result:accepted"

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"replica_taken_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "hub.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    {:ok, store: name}
  end

  defp ev(topic, seq, id \\ nil),
    do: %{
      "id" => id || "e#{topic}#{seq}",
      "topic" => topic,
      "seq" => seq,
      "node" => "n1",
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"i" => seq}
    }

  test "a run whose id another topic holds is refused and stores nothing", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "other", [ev("other", 1, @taken)])
    assert {:ok, 2, 2} = Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2)])

    assert {:error, {:id_taken, 3, @taken, "other", 1}} =
             Replica.apply(s, "r1", [ev("r1", 3, @taken), ev("r1", 4)])

    assert Replica.position(s, "r1") == 2
    assert {:ok, evs} = Reader.read(s, "r1", 0, 10)
    assert Enum.map(evs, & &1["seq"]) == [1, 2]
  end

  test "a taken id in the middle of a run refuses the whole run, not a prefix", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "other", [ev("other", 1, @taken)])

    assert {:error, {:id_taken, 2, @taken, "other", 1}} =
             Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2, @taken), ev("r1", 3)])

    assert Replica.position(s, "r1") == 0
    assert {:ok, []} = Reader.read(s, "r1", 0, 10)
  end

  test "an id held by the same topic at another seq is refused too", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "r1", [ev("r1", 1, @taken)])

    assert {:error, {:id_taken, 2, @taken, "r1", 1}} = Replica.apply(s, "r1", [ev("r1", 2, @taken)])
    assert Replica.position(s, "r1") == 1
  end
end
