defmodule Polianka.TopicLink.E2eTest do
  # architecture B4: the real node-side Link talking to the real Hub, with a bridge process standing in for the
  # websocket (frames go through Proto.encode/decode both ways)
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Projection}
  alias Polianka.EventStore.Reader
  alias Polianka.Projection.Portable
  alias Polianka.TestWait
  alias Polianka.TopicLink.{Catalog, Hub, Inbox, Proto, Replica}
  alias Polianka.TopicNode.Link

  @moduletag :tmp_dir
  @topic "e2e1"

  defmodule Bridge do
    @moduledoc false
    @behaviour Polianka.TopicNode.Link.Transport
    alias Polianka.TopicLink.{Hub, Proto}

    def connect(opts, owner) do
      hub = opts[:hub]
      conn = spawn(fn -> boot(hub, owner) end)
      {:ok, conn}
    end

    def send_frame(conn, text) do
      send(conn, {:out, text})
      :ok
    end

    def close(conn) do
      send(conn, :stop)
      :ok
    end

    defp boot(hub, owner) do
      Process.monitor(owner)
      loop(%{hub: hub, owner: owner, conn: self(), topic: nil})
    end

    defp loop(st) do
      receive do
        {:out, text} ->
          {:ok, f} = Proto.decode(text)
          loop(frame(st, f))

        {:topic_push, f} ->
          to_node(st, f)
          loop(st)

        :superseded ->
          send(st.owner, {:link_closed, st.conn, :superseded})

        :stop ->
          :ok

        {:DOWN, _, _, _, _} ->
          :ok
      end
    end

    defp frame(st, %{"t" => "hello", "topic" => topic} = f) do
      case Hub.register(st.hub, topic, st.conn, f) do
        {:ok, frames} -> Enum.each(frames, &to_node(st, &1))
        {:nack, reason, text} -> to_node(st, Proto.nack(reason, text))
      end

      %{st | topic: topic}
    end

    defp frame(st, %{"t" => "events"} = f),
      do: tap_state(st, fn -> Hub.events(st.hub, st.topic, st.conn, f["from_seq"], f["events"]) end)

    defp frame(st, %{"t" => "status"} = f), do: tap_state(st, fn -> Hub.status(st.hub, st.topic, st.conn, f) end)

    defp frame(st, %{"t" => "cmd_result"} = f),
      do: tap_state(st, fn -> Hub.cmd_result(st.hub, st.topic, st.conn, f["cmd_id"], {f["status"], f["result"]}) end)

    defp frame(st, %{"t" => "topic_register", "id" => id}), do: tap_state(st, fn -> to_node(st, Proto.ack(0, [id])) end)

    defp tap_state(st, fun) do
      fun.()
      st
    end

    defp to_node(st, f), do: send(st.owner, {:link_frame, st.conn, Proto.encode(f)})
  end

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    node = :"e2e_node_#{System.unique_integer([:positive])}"
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hubstore = :"e2e_hub_#{System.unique_integer([:positive])}"

    for {name, file} <- [{node, "topic.db"}, {hubstore, "hub.db"}] do
      start_supervised!(
        {EventStore, path: Path.join(dir, file), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )
    end

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"e2e_hubproc_#{System.unique_integer([:positive])}"
    start_supervised!({Hub, name: hub, store: hubstore}, id: hub)
    {:ok, node: node, hubstore: hubstore, hub: hub}
  end

  defp seed(store, from, to) do
    evs =
      Enum.map(from..to, fn i ->
        %{
          "id" => "e#{i}",
          "topic" => @topic,
          "ts" => "2026-12-01T10:00:00Z",
          "node" => "n",
          "type" => "post.created",
          "payload" => %{"i" => i}
        }
      end)

    {:ok, _} = EventStore.append(store, @topic, evs, 30_000)
  end

  defp start_link!(c, extra \\ []) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"e2e_link_#{System.unique_integer([:positive])}"
    me = self()

    opts =
      [
        name: name,
        topic: @topic,
        home: "m1",
        store: c.node,
        transport: Bridge,
        transport_opts: [hub: c.hub],
        release: "r1",
        window_epoch: 1,
        node_epoch: 1,
        backoff: {20, 80},
        pump_ms: 20,
        apply_fun: fn cmd ->
          send(me, {:applied, cmd})
          {:ok, %{"done" => true}}
        end
      ] ++ extra

    start_supervised!({Link, opts}, id: name)
    name
  end

  defp all(store) do
    Stream.unfold(0, fn after_seq ->
      case Reader.read(store, @topic, after_seq, 250) do
        {:ok, []} -> nil
        {:ok, evs} -> {evs, List.last(evs)["seq"]}
      end
    end)
    |> Enum.concat()
  end

  defp hash(store),
    do: all(store) |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1)) |> Projection.dump() |> Portable.hash()

  test "600 events reach the replica in order and the projections hash alike", c do
    seed(c.node, 1, 600)
    start_link!(c)
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 600 end, 15_000)

    assert Enum.map(all(c.hubstore), &{&1["seq"], &1["id"], &1["payload"]}) ==
             Enum.map(all(c.node), &{&1["seq"], &1["id"], &1["payload"]})

    assert hash(c.hubstore) == hash(c.node)
    assert %{"owner" => "topic_node", "home" => "m1"} = Catalog.get(c.hubstore, @topic)
  end

  test "events written after the link is up follow, and an acked node keeps nothing to resend", c do
    seed(c.node, 1, 3)
    link = start_link!(c)
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 3 end)
    seed(c.node, 4, 6)
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 6 end)
    TestWait.until(fn -> Link.state(link).acked == 6 end)
  end

  test "a hub that already holds the first events (a migrated topic) gets only the rest", c do
    seed(c.node, 1, 5)
    {:ok, evs} = Reader.read(c.node, @topic, 0, 3)
    {:ok, 3, 3} = Replica.apply(c.hubstore, @topic, evs)
    start_link!(c)
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 5 end)
    assert hash(c.hubstore) == hash(c.node)
  end

  test "a topic created on a node (the hub never saw it) becomes node-owned and replicates", c do
    seed(c.node, 1, 4)
    start_link!(c, window_epoch: 0)
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 4 end)
    assert %{"owner" => "topic_node", "home" => "m1"} = Catalog.get(c.hubstore, @topic)
    assert hash(c.hubstore) == hash(c.node)
  end

  test "a command queued before the node connects is applied once and answered", c do
    {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "say"})
    start_link!(c)
    assert_receive {:applied, %{"op" => "say"}}, 5_000
    TestWait.until(fn -> match?(%{"status" => "delivered"}, Hub.command_status(c.hub, @topic, "cmd-1")) end)
    assert Inbox.pending(c.hubstore, @topic) == []
  end

  test "after a reconnect the delivered command is not applied again", c do
    link = start_link!(c)
    TestWait.until(fn -> match?(%{up: true}, Hub.link(c.hub, @topic)) end)
    {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "say"})
    assert_receive {:applied, _}, 5_000
    TestWait.until(fn -> match?(%{"status" => "delivered"}, Hub.command_status(c.hub, @topic, "cmd-1")) end)

    %{conn: conn} = Link.state(link)
    send(link, {:link_closed, conn, :tcp_closed})
    TestWait.until(fn -> Link.state(link).conn not in [nil, conn] end)
    {:ok, "delivered"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "say"})
    refute_receive {:applied, _}, 300
  end

  test "W2/W3: a smoke node sends hello only, applies nothing and the hub applies nothing", c do
    seed(c.node, 1, 4)
    :ok = Catalog.put(c.hubstore, @topic, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 1})
    {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "say"})
    before = {hash(c.node), EventStore.meta_get(c.node, "hub_acked_seq")}
    link = start_link!(c, mode: :smoke)
    TestWait.until(fn -> Link.state(link).phase == :synced end)
    refute_receive {:applied, _}, 300
    assert Replica.position(c.hubstore, @topic) == 0
    assert Hub.link(c.hub, @topic) == nil
    assert {hash(c.node), EventStore.meta_get(c.node, "hub_acked_seq")} == before
    assert [%{"id" => "cmd-1"}] = Inbox.pending(c.hubstore, @topic)
  end

  test "S4: a node speaking a newer proto is told to update and stops retrying", c do
    assert {:nack, "proto", "update: rerun pjcode"} =
             Hub.register(c.hub, @topic, self(), %{
               "proto" => Proto.proto_version() + 5,
               "mode" => "normal",
               "home" => "m1"
             })
  end
end
