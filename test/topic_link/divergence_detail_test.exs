defmodule Polianka.TopicLink.DivergenceDetailTest do
  # A divergence is logged with the two ids at the seq, so the next one shows which side changed and when.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.EventStore
  alias Polianka.TopicLink.Replica

  @moduletag :tmp_dir
  @taken "steer-26627:result:accepted"

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"divergence_detail_#{System.unique_integer([:positive])}"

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

  test "divergence_at gives the hub's id and the node's id at the seq", %{store: s} do
    assert {:ok, 2, 2} = Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2)])

    assert %{seq: 2, stored: "er12", incoming: "X"} = Replica.divergence_at(s, "r1", [ev("r1", 2, "X")], 2)
  end

  test "a re-keyed id shows as the hub's re-keyed form", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "other", [ev("other", 1, @taken)])

    capture_log(fn ->
      assert {:ok, 1, 1} = Replica.apply(s, "r1", [ev("r1", 1, @taken)])
    end)

    assert %{stored: stored, incoming: @taken} = Replica.divergence_at(s, "r1", [ev("r1", 1, @taken)], 1)
    assert stored == "#{@taken}@r1:1"
  end

  test "a seq the hub has no row at has no stored id", %{store: s} do
    assert {:ok, 1, 1} = Replica.apply(s, "r1", [ev("r1", 1)])

    assert %{stored: nil, incoming: "X"} = Replica.divergence_at(s, "r1", [ev("r1", 9, "X")], 9)
  end

  test "divergence_text names the seq, both ids, the batch range, the hub position and the welcome", %{store: s} do
    assert {:ok, 2, 2} = Replica.apply(s, "r1", [ev("r1", 1), ev("r1", 2)])
    events = [ev("r1", 2, "X"), ev("r1", 3, "Y")]

    text =
      Replica.divergence_text(s, "r1", events, 2, %{from_seq: 2, position: 2, welcome_pos: 1, node_head: 9})

    assert text =~ "diverged at seq 2"
    assert text =~ ~s(hub holds "er12")
    assert text =~ ~s(node sent "X")
    assert text =~ "batch 2..3 (2 events) from 2"
    assert text =~ "hub position 2, welcome acked 1, node head 9"
  end
end
