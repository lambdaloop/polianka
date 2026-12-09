defmodule Polianka.TopicLink.ReplicaIdTakenTest do
  # A node event whose id the store already holds (another topic, or another seq) is stored under a re-keyed id
  # ("<id>@<topic>:<seq>") so the replica acks only seqs it really stored. Every re-key is logged.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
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

  test "an id another topic holds is re-keyed, stored, and logged; the node's seq is acked", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "other", [ev("other", 1, @taken)])
    assert {:ok, 2, 2} = Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2)])

    {result, log} =
      with_log([level: :warning], fn ->
        Replica.apply(s, "r1", [ev("r1", 3, @taken), ev("r1", 4)])
      end)

    assert {:ok, 4, 2} = result
    assert Replica.position(s, "r1") == 4
    assert log =~ @taken
    assert log =~ "@r1:3"

    assert {:ok, evs} = Reader.read(s, "r1", 0, 10)
    assert Enum.map(evs, & &1["seq"]) == [1, 2, 3, 4]
    assert Enum.at(evs, 2)["id"] == "#{@taken}@r1:3"
    assert Enum.at(evs, 3)["id"] == "er14"

    assert {:ok, [other]} = Reader.read(s, "other", 0, 10)
    assert other["id"] == @taken
  end

  test "a taken id in the middle of a run is re-keyed in place, so no seq is left as a hole", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "other", [ev("other", 1, @taken)])

    {result, _log} =
      with_log([level: :warning], fn ->
        Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2, @taken), ev("r1", 3)])
      end)

    assert {:ok, 3, 3} = result
    assert {:ok, evs} = Reader.read(s, "r1", 0, 10)
    assert Enum.map(evs, & &1["seq"]) == [1, 2, 3]
  end

  test "an id the same topic holds at another seq is re-keyed too", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "r1", [ev("r1", 1, @taken)])

    {result, log} =
      with_log([level: :warning], fn ->
        Replica.apply(s, "r1", [ev("r1", 2, @taken)])
      end)

    assert {:ok, 2, 1} = result
    assert log =~ "@r1:2"
    assert Replica.position(s, "r1") == 2
  end

  test "a resend of a re-keyed event is a duplicate, not a divergence", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "other", [ev("other", 1, @taken)])
    assert {:ok, 2, 2} = Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2)])

    assert {_, _} =
             with_log([level: :warning], fn -> Replica.apply(s, "r1", [ev("r1", 3, @taken)]) end)

    assert {:ok, 3, 0} = Replica.apply(s, "r1", [ev("r1", 2), ev("r1", 3, @taken)])
    assert Replica.position(s, "r1") == 3
  end
end
