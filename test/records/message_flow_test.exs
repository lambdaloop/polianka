defmodule Polianka.Records.MessageFlowTest do
  @moduledoc """
  Lane D1 end-to-end flows across stores and modes: a hub-stored message reaches the node's store and is delivered
  once (lane G's `Records.Link`, the one hub-to-node transport), c13 rule 5 (mode new needs the node's caps), and the switch moving open messages between the
  inbox and records (flip: backfill with the same ids, the old push leaves them out; rollback through the real
  Switch or the rollback flag: the open records go back to the inbox, carrying their id as `cmd_id`).
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import Polianka.Records.ReconcilerKit

  alias Polianka.EventStore
  alias Polianka.Records.{Link, Message, Store, Switch}
  alias Polianka.Test.D1Monitors
  alias Polianka.TopicLink.Inbox

  @k "message"

  defmodule HubLink do
    # stands in for Polianka.TopicNode.Link: answers the node's asks from the hub store, through JSON like the wire
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))
    def init(st), do: {:ok, st}

    def handle_call({:ask, q, args, _t}, _from, st) do
      args = args |> JSON.encode!() |> JSON.decode!()

      reply =
        case Polianka.TopicLink.RecordsLink.serve(st.hub, st.topic, q, args) do
          {:ok, m} -> {:ok, m |> JSON.encode!() |> JSON.decode!()}
          e -> e
        end

      {:reply, reply, st}
    end
  end

  defp frame(text), do: %{"op" => "send", "topic" => "t1", "args" => %{"message" => text, "session" => "a"}}

  defp event_store(dir) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"flow_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "f.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    name
  end

  test "a message stored at the hub reaches the node's store and is delivered once" do
    hub = start_store(:conn)
    node = start_store(:event_store)
    {:ok, _} = Switch.set(hub, "lili", @k, "t1", "new")
    {:ok, _} = Message.store_command(hub, "t1", "topic:c1", frame("hi"), 30_000)

    # the node starts all old: the link follows the hub's switch record, then carries the message
    assert Switch.old?(node, @k, "t1")
    link = start_supervised!({HubLink, hub: hub, topic: "t1"})
    rl = start_supervised!({Link, store: node, topic: "t1", link: link, every_ms: 3_600_000, name: nil})
    assert %{pulled: pulled} = Link.sync(rl)
    assert pulled >= 1
    assert %{pulled: 0} = Link.sync(rl)
    assert Switch.new?(node, @k, "t1")
    assert %{state: "new"} = Store.get(node, @k, "topic:c1", "request")
    {:ok, got} = Agent.start_link(fn -> [] end)
    hand = fn r -> Agent.update(got, &[r.id | &1]) && {:ok, %{"accepted" => true}} end
    delivered? = fn r -> Agent.get(got, &Enum.count(&1, fn id -> id == r.id end)) end
    start_runner(node, reconciler: Message, kinds: [@k], state: %{store: node, hand: hand, delivered?: delivered?})

    assert %{data: %{"model_got" => 1}} = await_request_state(node, @k, "topic:c1", "done")
    assert Agent.get(got, & &1) == ["topic:c1"]
    assert D1Monitors.violations(node) == []

    # the node's advance goes back to the hub, so the sender sees it delivered
    assert %{pushed: pushed} = Link.sync(rl)
    assert pushed >= 1
    assert %{state: "done"} = Store.get(hub, @k, "topic:c1", "request")
  end

  test "c13 rule 5: mode new routes to records only when the node's hello lists the message cap" do
    s = start_store(:conn)
    {:ok, _} = Switch.set(s, "lili", @k, "t1", "new")
    assert Message.route(s, "t1", frame("x"), nil) == :old
    assert Message.route(s, "t1", frame("x"), ["append", "records/1"]) == :old
    assert Message.route(s, "t1", frame("x"), ["append" | Switch.caps()]) == :records
    assert Message.route(s, "t1", %{"op" => "presence_ping"}, Switch.caps()) == :old
  end

  test "flip to new backfills the inbox; rollback through Switch re-queues open records with their id", %{
    tmp_dir: dir
  } do
    s = event_store(dir)
    caps = Switch.caps()
    {:ok, _} = Inbox.enqueue(s, "t1", "topic:c1", frame("old one"), 600_000)

    {:ok, _} = Switch.set(s, "lili", @k, "t1", "new")
    assert Message.route(s, "t1", frame("x"), caps) == :records
    assert %{state: "new"} = Store.get(s, @k, "topic:c1", "request")
    # the old push leaves out what the records path now owns
    assert Message.old_items(Inbox.pending(s, "t1"), s, "t1", :records) == []

    # a send in mode new (records only), then c1 is delivered by the records path
    {:ok, _} = Message.store_command(s, "t1", "topic:c2", frame("new one"), 30_000)
    {:ok, _} = Store.advance(s, "node:t1", @k, "topic:c1", "done", %{reason: "delivered"})
    assert Message.taken(s, "topic:c1") == "delivered"
    assert Message.taken(s, "topic:c2") == nil

    # rollback through the real switch: the open record goes back to the old queue, with cmd_id
    {:ok, _} = Switch.set(s, "lili", @k, "t1", "old")
    assert Message.route(s, "t1", frame("x"), caps) == :old
    pending = Inbox.pending(s, "t1")
    c2 = Enum.find(pending, &(&1["id"] == "topic:c2"))
    assert c2["cmd"]["cmd_id"] == "topic:c2"
    assert c2["cmd"]["args"]["message"] == "new one"
    assert Message.old_items(pending, s, "t1", :old) == pending
    # a repeat adds nothing
    assert Message.route(s, "t1", frame("x"), caps) == :old
    assert length(Inbox.pending(s, "t1")) == length(pending)
  end

  test "the rollback flag wins over a stored mode new", %{tmp_dir: dir} do
    s = event_store(dir)
    {:ok, _} = Switch.set(s, "lili", @k, "t1", "new")
    assert Message.route(s, "t1", frame("x"), Switch.caps()) == :records
    {:ok, _} = Message.store_command(s, "t1", "topic:c3", frame("open"), 30_000)

    Polianka.Config.put_test(:records_rollback, true)
    assert Message.route(s, "t1", frame("x"), Switch.caps()) == :old
    assert [%{"id" => "topic:c3", "cmd" => %{"cmd_id" => "topic:c3"}}] = Inbox.pending(s, "t1")
  end
end
