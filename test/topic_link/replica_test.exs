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

  test "stored events are announced, so the hub's topic server and pages follow the node", %{store: s} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, EventStore.events_channel())
    assert {:ok, 2, 2} = Replica.apply(s, "r_ann", Enum.map(1..2, &ev(&1, "r_ann")))
    assert_receive {:appended, "r_ann", [%{"seq" => 1, "id" => "er_ann1"}, %{"seq" => 2, "payload" => %{"i" => 2}}]}
  end

  test "the hub makes the transcript of replicated session events, as the hub's writer did before the migration",
       %{store: s} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    start_supervised!(Polianka.TopicLink.Transcribe)
    sid = "s_tr1"

    evs = [
      %{ev(1, "r_tr") | "type" => "user", "payload" => %{"sid" => sid, "text" => "hello", "actor" => "human"}},
      %{ev(2, "r_tr") | "type" => "thinking", "payload" => %{"sid" => sid, "text" => "hmm"}},
      %{ev(3, "r_tr") | "type" => "text_done", "payload" => %{"sid" => sid, "text" => "**hi**"}}
    ]

    assert {:ok, 3, 3} = Replica.apply(s, "r_tr", evs)
    kinds = fn -> Reader.entities(s, "transcript_entry", sid) |> Enum.map(&elem(&1, 1)["kind"]) |> Enum.sort() end
    Polianka.TestWait.until(fn -> kinds.() == ["assistant_text", "thinking", "user"] end)

    # idempotent: a backfill over the same events adds nothing
    assert Polianka.TopicLink.Transcribe.backfill(s, "r_tr", 1) == 3
    assert length(kinds.()) == 3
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

  describe "a hub-side event at the node's seq (the 846356 incident)" do
    # the hub appended its own event at seq 3 (plain EventStore.append), the node numbered another one 3
    defp stray_at_3(s) do
      {:ok, 2, 2} = Replica.apply(s, "r1", Enum.map(1..2, &ev/1))

      assert {:ok, [3]} =
               EventStore.append(s, "r1", [
                 %{"id" => "hubev", "type" => "command.created", "node" => "hub", "payload" => %{}}
               ])
    end

    test "a node event at a taken seq is a divergence, not a silent refusal", %{store: s} do
      stray_at_3(s)
      assert {:error, {:diverged, 3}} = Replica.apply(s, "r1", Enum.map(3..4, &ev/1))
      assert Replica.position(s, "r1") == 3
    end

    test "the same event at that seq is only a duplicate", %{store: s} do
      {:ok, 3, 3} = Replica.apply(s, "r1", Enum.map(1..3, &ev/1))
      assert {:ok, 3, 0} = Replica.apply(s, "r1", Enum.map(2..3, &ev/1))
    end

    test "heal moves the hub's events out, returns them, and the node's frame then applies", %{store: s} do
      stray_at_3(s)
      assert {:ok, [%{"id" => "hubev", "type" => "command.created"}]} = Replica.heal(s, "r1", 3)
      assert Replica.position(s, "r1") == 2
      assert {:ok, [%{"id" => "stray~hubev", "seq" => 3}]} = Reader.read(s, Replica.stray_topic("r1"), 0, 10)
      assert {:ok, 4, 2} = Replica.apply(s, "r1", Enum.map(3..4, &ev/1))
      assert {:ok, evs} = Reader.read(s, "r1", 0, 10)
      assert Enum.map(evs, & &1["id"]) == ["er11", "er12", "er13", "er14"]
    end

    test "a second heal into the same stray topic goes above the first one's seqs", %{store: s} do
      stray_at_3(s)
      assert {:ok, [_]} = Replica.heal(s, "r1", 3)
      {:ok, 4, 2} = Replica.apply(s, "r1", Enum.map(3..4, &ev/1))
      {:ok, [5]} = EventStore.append(s, "r1", [%{"id" => "hub2", "type" => "command.created", "node" => "hub"}])

      # the node numbered the first stray under its own seq too: the same id comes round again
      {:ok, [6]} = EventStore.append(s, "r1", [%{"id" => "hubev", "type" => "command.created", "node" => "hub"}])

      assert {:ok, [%{"id" => "er13"}, %{"id" => "er14"}, %{"id" => "hub2"}, %{"id" => "hubev"}]} =
               Replica.heal(s, "r1", 3)

      assert {:ok, evs} = Reader.read(s, Replica.stray_topic("r1"), 0, 10)

      assert [{3, "stray~hubev"}, {4, "stray~er13"}, {5, "stray~er14"}, {6, "stray~hub2"}, {7, again}] =
               Enum.map(evs, &{&1["seq"], &1["id"]})

      assert again =~ ~r/^stray~hubev~\d+$/
    end

    test "heal hands back every stray, also past the store's page of 1000", %{store: s} do
      {:ok, 2, 2} = Replica.apply(s, "r1", Enum.map(1..2, &ev/1))
      evs = for i <- 1..1_200, do: %{"id" => "hub#{i}", "type" => "command.created", "node" => "hub", "payload" => %{}}
      {:ok, _} = EventStore.append(s, "r1", evs)

      assert {:ok, strays} = Replica.heal(s, "r1", 3)
      assert Enum.map(strays, & &1["id"]) == Enum.map(1..1_200, &"hub#{&1}")
      assert Replica.position(s, "r1") == 2
    end
  end
end
