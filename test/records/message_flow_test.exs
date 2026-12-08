defmodule Polianka.Records.MessageFlowTest do
  @moduledoc """
  Lane D1 end-to-end flows across stores: a hub-stored message reaches the node's store and is delivered once (lane
  G's `Records.Link`, the one hub-to-node transport), c13 rule 5 (records need the node's caps), and the first
  records route moving open inbox messages to records (backfill with the same ids, the old push leaves them out).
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
    # Records.Link still syncs a topic only once some kind's switch is not old (lib/polianka/records/link.ex:97)
    {:ok, _} = Message.store_command(hub, "t1", "topic:c1", frame("hi"), 30_000)

    link = start_supervised!({HubLink, hub: hub, topic: "t1"})
    rl = start_supervised!({Link, store: node, topic: "t1", link: link, every_ms: 3_600_000, name: nil})
    assert %{pulled: pulled} = Link.sync(rl)
    assert pulled >= 1
    assert %{pulled: 0} = Link.sync(rl)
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

  test "c13 rule 5: a message routes to records only when the node's hello lists the message cap" do
    s = start_store(:conn)
    assert Message.route(s, "t1", frame("x"), nil) == :old
    assert Message.route(s, "t1", frame("x"), ["append", "records/1"]) == :old
    assert Message.route(s, "t1", frame("x"), ["append" | Switch.caps()]) == :records
    assert Message.route(s, "t1", %{"op" => "presence_ping"}, Switch.caps()) == :old
    # the model list read keeps the command path, so the hub gets the node's list, not a queued ack
    list = %{"op" => "rpc", "rpc" => %{"type" => "get_available_models"}, "topic" => "t1"}
    assert Message.route(s, "t1", list, Switch.caps()) == :old
  end

  test "the first records route backfills the inbox and the old push leaves the records out", %{tmp_dir: dir} do
    s = event_store(dir)
    caps = Switch.caps()
    {:ok, _} = Inbox.enqueue(s, "t1", "topic:c1", frame("old one"), 600_000)

    assert Message.route(s, "t1", frame("x"), caps) == :records
    assert %{state: "new"} = Store.get(s, @k, "topic:c1", "request")
    # the old push leaves out what the records path now owns
    assert Message.old_items(Inbox.pending(s, "t1"), s, "t1", :records) == []
    # a node without the cap still gets the old queue
    assert Message.old_items(Inbox.pending(s, "t1"), s, "t1", :old) == Inbox.pending(s, "t1")
  end
end
