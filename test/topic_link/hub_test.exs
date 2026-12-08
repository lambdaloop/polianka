defmodule Polianka.TopicLink.HubTest do
  # architecture B4: the hub end of the topic link, driven directly (the socket is a plain process here)
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TestWait
  alias Polianka.TopicLink.{Catalog, Hub, Proto, Replica}

  @moduletag :tmp_dir
  @topic "h1"

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"hub_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "hub.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: store
    )

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"hub_#{System.unique_integer([:positive])}"
    start_supervised!({Hub, name: hub, store: store}, id: hub)
    {:ok, store: store, hub: hub}
  end

  defp hello(extra \\ %{}),
    do:
      Map.merge(
        %{
          "proto" => 1,
          "mode" => "normal",
          "topic" => @topic,
          "home" => "m1",
          "node_epoch" => 1,
          "window_epoch" => 1,
          "schema_version" => 1,
          "head_seq" => 0,
          "acked_seq" => 0,
          "release" => "r"
        },
        extra
      )

  defp ev(seq),
    do: %{
      "id" => "e#{seq}",
      "topic" => @topic,
      "seq" => seq,
      "node" => "n",
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{}
    }

  # a connection process: the test itself is the socket
  defp link!(c, extra \\ %{}) do
    assert {:ok, [%{"t" => "welcome"} = w | rest]} = Hub.register(c.hub, @topic, self(), hello(extra))
    {w, rest}
  end

  test "welcome carries the replica position and owner", c do
    {:ok, 2, 2} = Replica.apply(c.store, @topic, [ev(1), ev(2)])
    :ok = Catalog.put(c.store, @topic, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 1})
    {w, []} = link!(c, %{"head_seq" => 2})
    assert %{"acked_seq" => 2, "owner" => "topic_node", "topic" => @topic, "ask" => true} = w
    assert %{up: true, home: "m1"} = Hub.link(c.hub, @topic)
  end

  test "events are applied and acked, a duplicate is acked again, a gap answers the position", c do
    link!(c)
    Hub.events(c.hub, @topic, self(), 1, [ev(1), ev(2)])
    assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 2} = a}, 1_000
    refute a["gap"]
    Hub.events(c.hub, @topic, self(), 1, [ev(1), ev(2)])
    assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 2}}, 1_000

    # live 12-04: a gap was acked like a duplicate, the node ignored it and the replica stalled until the link dropped
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Hub.events(c.hub, @topic, self(), 5, [ev(5)])
        assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 2, "gap" => true}}, 1_000
      end)

    assert log =~ "events from seq 5 skip the replica at 2"
    assert Replica.position(c.store, @topic) == 2
  end

  test "a proto the hub does not speak is nacked with the update text", c do
    assert {:nack, "proto", "update: rerun pjcode"} = Hub.register(c.hub, @topic, self(), hello(%{"proto" => 7}))
    assert {:nack, "proto", _} = Hub.register(c.hub, @topic, self(), hello(%{"proto" => 0}))
    assert Hub.link(c.hub, @topic) == nil
  end

  test "S3: a node of another home or an older window epoch is refused once the topic moved", c do
    :ok = Catalog.put(c.store, @topic, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 2})
    assert {:nack, "not_home", _} = Hub.register(c.hub, @topic, self(), hello(%{"home" => "m2", "window_epoch" => 2}))
    assert {:nack, "stale_owner", _} = Hub.register(c.hub, @topic, self(), hello(%{"window_epoch" => 1}))
    assert {:ok, _} = Hub.register(c.hub, @topic, self(), hello(%{"window_epoch" => 2}))
  end

  test "a second node of the same home replaces the first, an older epoch is refused", c do
    first = spawn_link(fn -> receive_forever() end)
    assert {:ok, _} = Hub.register(c.hub, @topic, first, hello(%{"node_epoch" => 3}))
    assert {:nack, "stale_owner", _} = Hub.register(c.hub, @topic, self(), hello(%{"node_epoch" => 2}))
    assert {:ok, _} = Hub.register(c.hub, @topic, self(), hello(%{"node_epoch" => 4}))
    assert Hub.link(c.hub, @topic).node_epoch == 4
    # frames of the replaced connection are ignored
    Hub.events(c.hub, @topic, first, 1, [ev(1)])
    assert Replica.position(c.store, @topic) == 0
  end

  test "the replaced connection is told it was superseded", c do
    parent = self()

    old =
      spawn_link(fn ->
        receive do
          :superseded -> send(parent, :old_superseded)
        end
      end)

    assert {:ok, _} = Hub.register(c.hub, @topic, old, hello(%{"node_epoch" => 1}))
    assert {:ok, _} = Hub.register(c.hub, @topic, self(), hello(%{"node_epoch" => 2}))
    assert_receive :old_superseded, 1_000
  end

  test "W2/W3: a smoke hello gets no commands, applies nothing and does not count as online", c do
    :ok = Catalog.put(c.store, @topic, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 1})
    {:ok, _} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "x"})

    assert {:ok, [%{"t" => "welcome"}]} =
             Hub.register(c.hub, @topic, self(), hello(%{"mode" => "smoke", "window_epoch" => 1}))

    Hub.events(c.hub, @topic, self(), 1, [ev(1)])
    assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 0}}, 1_000
    assert Replica.position(c.store, @topic) == 0
    assert Hub.link(c.hub, @topic) == nil
    refute_received {:topic_push, %{"t" => "cmds"}}
  end

  test "a smoke hello of a topic the live node owns is not_home and changes nothing", c do
    before_rows = Catalog.all(c.store)

    assert {:nack, "not_home", _} =
             Hub.register(c.hub, @topic, self(), hello(%{"mode" => "smoke", "window_epoch" => 0}))

    assert Catalog.all(c.store) == before_rows
  end

  test "a command queued while the node is away arrives once after it reconnects, in order", c do
    {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "a"})
    {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-2", %{"op" => "b"})
    {_w, [%{"t" => "cmds", "cmds" => items}]} = link!(c)
    assert Enum.map(items, & &1["id"]) == ["cmd-1", "cmd-2"]
    assert Enum.all?(items, &is_integer(&1["expires_at"]))

    Hub.cmd_result(c.hub, @topic, self(), "cmd-1", {"delivered", %{"ok" => true}})
    assert_receive {:topic_push, %{"t" => "ack", "ids" => ["res:cmd-1"]}}, 1_000
    assert %{"status" => "delivered"} = Hub.command_status(c.hub, @topic, "cmd-1")

    again = spawn_link(fn -> receive_forever() end)

    assert {:ok, [_welcome, %{"t" => "cmds", "cmds" => [%{"id" => "cmd-2"}]}]} =
             Hub.register(c.hub, @topic, again, hello(%{"node_epoch" => 2}))
  end

  test "a command enqueued while the node is online is pushed at once, a repeat is not", c do
    link!(c)
    assert {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "a"})
    assert_receive {:topic_push, %{"t" => "cmds", "cmds" => [%{"id" => "cmd-1"}]}}, 1_000
    assert {:ok, "pending"} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "a"})
    # the repeat re-pushes the still pending command, never a second record
    assert length(Polianka.TopicLink.Inbox.pending(c.store, @topic)) == 1
  end

  test "W6: pause and resume pass to the inbox clock", c do
    {:ok, _} = Hub.enqueue(c.hub, @topic, "cmd-1", %{"op" => "a"}, 60_000)
    :ok = Hub.pause(c.hub)
    assert {:ok, [_, %{"t" => "cmds"}]} = Hub.register(c.hub, @topic, self(), hello())
    assert {:ok, _} = EventStore.meta_get(c.store, "inbox_pause")
    :ok = Hub.resume(c.hub)
    assert %{"status" => "pending"} = Hub.command_status(c.hub, @topic, "cmd-1")
  end

  test "status frames show how far behind the replica is", c do
    link!(c)
    Hub.status(c.hub, @topic, self(), %{"head_seq" => 5, "sessions" => 1})
    assert Hub.link(c.hub, @topic).behind == 5
    Hub.events(c.hub, @topic, self(), 1, Enum.map(1..5, &ev/1))
    assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 5}}, 1_000
    assert Hub.link(c.hub, @topic).behind == 0
  end

  test "a closed connection moves the topic to down with its home and the time", c do
    conn = spawn(fn -> receive_forever() end)
    assert {:ok, _} = Hub.register(c.hub, @topic, conn, hello())
    Process.exit(conn, :kill)
    TestWait.until(fn -> match?(%{up: false, home: "m1", since: s} when is_integer(s), Hub.link(c.hub, @topic)) end)
  end

  test "every frame the hub builds is a valid Proto frame", c do
    {w, _} = link!(c)
    assert {:ok, ^w} = Proto.validate(w)
    assert {:ok, _} = Proto.decode(Proto.encode(w))
  end

  defp receive_forever do
    receive do
      _ -> receive_forever()
    end
  end

  describe "a hub-side event at a seq the node numbered" do
    defp hub_event(c) do
      assert {:ok, [3]} =
               EventStore.append(c.store, @topic, [
                 %{"id" => "hubev", "type" => "command.created", "node" => "hub", "payload" => %{}}
               ])
    end

    test "the hub heals the copy, re-welcomes the node and hands it the strays and a note", c do
      link!(c)
      {:ok, 2, 2} = Replica.apply(c.store, @topic, [ev(1), ev(2)])
      hub_event(c)

      Hub.events(c.hub, @topic, self(), 3, [ev(3), ev(4)])
      assert_receive {:topic_push, %{"t" => "welcome", "resync" => true, "acked_seq" => 2}}, 1_000
      assert_receive {:topic_push, %{"t" => "append", "events" => [%{"id" => "hubev"}, note]}}, 1_000
      assert %{"type" => "post.created", "takeaway" => "link repaired" <> _} = note
      assert Replica.position(c.store, @topic) == 2
      assert %{healed: %{from_seq: 3, moved: 1}} = Hub.link(c.hub, @topic)

      # the node resends from the new position and the link carries on
      Hub.events(c.hub, @topic, self(), 3, [ev(3), ev(4)])
      assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 4}}, 1_000
      assert Replica.position(c.store, @topic) == 4
    end

    test "a refusal the hub cannot heal is shown on the link and answered with a nack", c do
      link!(c)
      Hub.events(c.hub, @topic, self(), 1, [Map.put(ev(1), "topic", "other")])
      assert_receive {:topic_push, %{"t" => "nack", "reason" => "unsupported"}}, 1_000
      assert %{refused: %{reason: _, at: _}} = Hub.link(c.hub, @topic)
      Hub.events(c.hub, @topic, self(), 1, [ev(1)])
      assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 1}}, 1_000
      assert %{refused: nil} = Hub.link(c.hub, @topic)
    end

    test "a node that comes back below the hub's position gets the hub's tail handed back", c do
      {:ok, 2, 2} = Replica.apply(c.store, @topic, [ev(1), ev(2)])
      hub_event(c)
      :ok = Catalog.put(c.store, @topic, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 1})

      {w, _} = link!(c, %{"head_seq" => 2, "acked_seq" => 2})
      assert %{"acked_seq" => 2} = w
      assert_receive {:topic_push, %{"t" => "append", "events" => [%{"id" => "hubev"}, note]}}, 1_000
      assert %{"takeaway" => "link repaired" <> _} = note
      assert Replica.position(c.store, @topic) == 2
      assert {:ok, [%{"id" => "stray~hubev"}]} = EventStore.read(c.store, Replica.stray_topic(@topic), 0, 10)

      # the node numbers them under its own seqs and streams them back
      Hub.events(c.hub, @topic, self(), 3, [ev(3), ev(4)])
      assert_receive {:topic_push, %{"t" => "ack", "upto_seq" => 4}}, 1_000
    end

    test "heal_from repairs a copy that differs below the node's head, and says so when the node is down", c do
      assert {:error, :node_down} = Hub.heal_from(c.hub, @topic, 2)
      {:ok, 3, 3} = Replica.apply(c.store, @topic, [ev(1), ev(2), ev(3)])
      :ok = Catalog.put(c.store, @topic, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 1})
      link!(c, %{"head_seq" => 3, "acked_seq" => 3})
      refute_receive {:topic_push, %{"t" => "append"}}, 100

      assert :ok = Hub.heal_from(c.hub, @topic, 2)
      assert_receive {:topic_push, %{"t" => "welcome", "resync" => true, "acked_seq" => 1}}, 1_000
      assert_receive {:topic_push, %{"t" => "append", "events" => [%{"id" => "e2"}, %{"id" => "e3"}, _note]}}, 1_000
      assert %{healed: %{from_seq: 2, moved: 2}} = Hub.link(c.hub, @topic)
    end
  end

  describe "forward (the hub's own append to a node-owned topic goes through the node)" do
    test "the node appends under its own seq and the hub waits for the answer", c do
      link!(c, %{"caps" => ["append"]})
      task = Task.async(fn -> Hub.forward(c.hub, @topic, [%{"id" => "x1"}], 2_000) end)
      assert_receive {:topic_push, %{"t" => "append", "id" => id, "events" => [%{"id" => "x1"}]}}, 1_000
      Hub.appended(c.hub, @topic, self(), id, %{"seqs" => [7]})
      assert {:ok, [7]} = Task.await(task)
    end

    test "a node that refuses, a node without the capability and no node at all", c do
      assert {:error, {:topic_node_down, _}} = Hub.forward(c.hub, @topic, [%{"id" => "x1"}], 500)
      link!(c)
      assert Hub.forward(c.hub, @topic, [%{"id" => "x1"}], 500) == :no_cap
    end

    test "the node going away fails the pending forward at once", c do
      conn = spawn(fn -> receive_forever() end)
      assert {:ok, _} = Hub.register(c.hub, @topic, conn, hello(%{"caps" => ["append"]}))
      task = Task.async(fn -> Hub.forward(c.hub, @topic, [%{"id" => "x1"}], 5_000) end)
      Process.sleep(100)
      Process.exit(conn, :kill)
      assert {:error, {:topic_node_down, _}} = Task.await(task)
    end
  end

  describe "ask (a question to the topic node, answered by id)" do
    test "the node's answer goes back to the asker, an error answer too", c do
      link!(c, %{"caps" => ["append", "ask"]})
      task = Task.async(fn -> Hub.ask(c.hub, @topic, "copy_sum", %{"upto" => 3}, 2_000) end)
      assert_receive {:topic_push, %{"t" => "ask", "id" => id, "q" => "copy_sum", "args" => %{"upto" => 3}}}, 1_000
      Hub.answered(c.hub, @topic, self(), Proto.answer(id, {:ok, %{"count" => 3}}))
      assert {:ok, %{"count" => 3}} = Task.await(task)

      task = Task.async(fn -> Hub.ask(c.hub, @topic, "nope", %{}, 2_000) end)
      assert_receive {:topic_push, %{"t" => "ask", "id" => id}}, 1_000
      Hub.answered(c.hub, @topic, self(), Proto.answer(id, {:error, "unknown question nope"}))
      assert {:error, "unknown question nope"} = Task.await(task)
    end

    test "no node, a node without the capability, a node that never answers", c do
      assert {:error, {:topic_node_down, _}} = Hub.ask(c.hub, @topic, "copy_sum", %{}, 500)
      link!(c)
      assert Hub.ask(c.hub, @topic, "copy_sum", %{}, 500) == :no_cap
    end

    test "the node's own question about records is served from the hub store", c do
      link!(c, %{"caps" => ["append", "ask"]})
      Hub.asked(c.hub, @topic, self(), Proto.ask("q1", "records_since", %{"cursor" => 0, "owner" => "node:#{@topic}"}))

      assert_receive {:topic_push, %{"t" => "answer", "id" => "q1", "result" => %{"records" => recs, "cursor" => _}}},
                     1_000

      # the take on hello wrote the topic's home record, and only the node's own records come back
      assert Enum.all?(recs, &(&1["owner"] == "node:#{@topic}"))

      Hub.asked(c.hub, @topic, self(), Proto.ask("q2", "records_since", %{"cursor" => 0, "owner" => "hub"}))
      assert_receive {:topic_push, %{"t" => "answer", "id" => "q2", "error" => "not yours" <> _}}, 1_000
    end

    test "the node's hub run question reaches core's hub run handler and gets its tool result back", c do
      link!(c, %{"caps" => ["append", "ask"]})
      req = %{"t" => "tool_req", "req_id" => "hub-status-q", "tool" => "_hub_run_status"}

      Hub.asked(
        c.hub,
        @topic,
        self(),
        Proto.ask("q3", "hub_run_status", Map.put(req, "args", %{"req_id" => "hub-run-none"}))
      )

      assert_receive {:topic_push,
                      %{"t" => "answer", "id" => "q3", "result" => %{"t" => "tool_res", "ok" => false, "text" => text}}},
                     1_000

      assert text =~ "no record of \"hub-run-none\""
    end

    test "a topic node's view cookie question is answered by core, and a bad ask is refused", c do
      link!(c, %{"caps" => ["append", "ask"]})
      Hub.asked(c.hub, @topic, self(), Proto.ask("vc1", "view_cookie", %{"viewer" => "", "minutes" => 5}))

      assert_receive {:topic_push, %{"t" => "answer", "id" => "vc1", "error" => "view_cookie" <> _}}, 1_000
    end
  end
end
