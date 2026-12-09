defmodule Polianka.TopicNode.LinkTest do
  # architecture B3b: the node's link to the hub, driven through a fake transport (no hub exists yet)
  use ExUnit.Case, async: false
  alias Polianka.Events.LiveOut
  alias Polianka.EventStore
  alias Polianka.TopicLink.Proto
  alias Polianka.TopicNode.{Link, Outbox}

  @moduletag :tmp_dir
  @topic "lk1"

  defmodule Fake do
    @moduledoc false
    @behaviour Polianka.TopicNode.Link.Transport
    alias Polianka.TopicLink.Proto

    def connect(opts, owner) do
      send(opts[:test], {:connect, owner})

      if :atomics.get(opts[:refuse], 1) == 1 do
        {:error, :refused}
      else
        conn = make_ref()
        send(opts[:test], {:connected, conn})
        {:ok, conn}
      end
    end

    def send_frame(conn, text) do
      {:ok, f} = Proto.decode(text)
      send(:persistent_term.get({__MODULE__, :test}), {:sent, conn, f})
      :ok
    end

    def close(conn) do
      send(:persistent_term.get({__MODULE__, :test}), {:closed, conn})
      :ok
    end
  end

  setup %{tmp_dir: dir} do
    :persistent_term.put({Fake, :test}, self())
    on_exit(fn -> :persistent_term.erase({Fake, :test}) end)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"link_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "topic.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: store
    )

    {:ok, store: store, refuse: :atomics.new(1, [])}
  end

  defp ev(i),
    do: %{
      "id" => "e#{i}",
      "topic" => @topic,
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"i" => i}
    }

  defp seed(store, n), do: {:ok, _} = EventStore.append(store, @topic, Enum.map(1..n, &ev/1), 10_000)

  defp start_link!(c, extra \\ []) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"link_#{System.unique_integer([:positive])}"

    opts =
      [
        name: name,
        topic: @topic,
        home: "h1",
        store: c.store,
        transport: Fake,
        transport_opts: [test: self(), refuse: c.refuse],
        release: "rel1",
        backoff: {20, 80},
        pump_ms: 30,
        append_fun: fn evs -> EventStore.append(c.store, @topic, Enum.map(evs, &stamp/1), 10_000) end
      ]
      |> Keyword.merge(extra)

    start_supervised!({Link, opts}, id: name)
    name
  end

  defp stamp(e), do: Map.merge(%{"topic" => @topic, "ts" => "2026-12-01T10:00:00Z"}, e)

  defp hub(link, conn, frame), do: send(link, {:link_frame, conn, Proto.encode(frame)})

  defp hello!(link) do
    assert_receive {:connect, _owner}, 1_000
    assert_receive {:connected, conn}, 1_000
    assert_receive {:sent, ^conn, %{"t" => "hello"} = h}, 1_000
    {conn, h}
  end

  test "hello says who the node is and where its events stand", c do
    seed(c.store, 3)
    link = start_link!(c)
    {_conn, h} = hello!(link)
    assert %{"proto" => 1, "mode" => "normal", "topic" => @topic, "home" => "h1", "release" => "rel1"} = h
    assert h["head_seq"] == 3 and h["acked_seq"] == 0 and h["schema_version"] == 1
  end

  test "hello carries the hub token when one is set and none when not", c do
    link = start_link!(c, token: "sekret")
    {_conn, h} = hello!(link)
    assert h["token"] == "sekret"
  end

  test "hello has no token key without a token", c do
    link = start_link!(c)
    {_conn, h} = hello!(link)
    refute Map.has_key?(h, "token")
  end

  test "status carries the head seq so the hub can say how far behind its replica is", c do
    seed(c.store, 4)
    link = start_link!(c, status_fun: fn -> %{"sessions" => 1} end)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 4}))
    assert_receive {:sent, ^conn, %{"t" => "status", "sessions" => 1, "head_seq" => 4}}, 1_000
  end

  test "after welcome the topic_register comes first, then the events past the hub's count", c do
    seed(c.store, 5)
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 2}))
    assert_receive {:sent, ^conn, %{"t" => "topic_register", "topic" => @topic, "home" => "h1"}}, 1_000
    assert_receive {:sent, ^conn, %{"t" => "events", "from_seq" => 3, "events" => evs}}, 1_000
    assert Enum.map(evs, & &1["seq"]) == [3, 4, 5]
    assert %{phase: :synced, acked: 2, sent: 5} = Link.state(link)
  end

  test "an ack moves hub_acked_seq and the register frame leaves the outbox", c do
    seed(c.store, 2)
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic))
    assert_receive {:sent, ^conn, %{"t" => "events"}}, 1_000
    hub(link, conn, Proto.ack(2, ["reg:" <> @topic]))
    assert %{acked: 2} = Link.state(link)
    assert {:ok, "2"} = EventStore.meta_get(c.store, "hub_acked_seq")
    assert Outbox.pending(c.store) == []
  end

  test "new events are streamed as they are written", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic))
    seed(c.store, 2)
    assert_receive {:sent, ^conn, %{"t" => "events", "events" => evs}}, 1_000
    assert length(evs) == 2
  end

  test "a hub restored from a backup acks lower and the gap is sent again", c do
    seed(c.store, 4)
    EventStore.meta_put(c.store, "hub_acked_seq", "4")
    link = start_link!(c)
    {conn, h} = hello!(link)
    assert h["acked_seq"] == 4
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 1}))
    assert_receive {:sent, ^conn, %{"t" => "events", "from_seq" => 2}}, 1_000
    assert {:ok, "1"} = EventStore.meta_get(c.store, "hub_acked_seq")
  end

  # live 12-04: one frame the hub could not take (a gap) left the window full of frames it dropped; the node ignored
  # the hub's ack of its old position and the replica stalled until the link dropped
  test "an ack with gap rewinds the stream to the hub's seq, a plain lower ack does not", c do
    seed(c.store, 6)
    link = start_link!(c, page: 1)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0}))

    for s <- 1..4, do: assert_receive({:sent, ^conn, %{"t" => "events", "from_seq" => ^s}}, 1_000)
    refute_receive {:sent, ^conn, %{"t" => "events"}}, 150
    assert %{acked: 0, sent: 4} = Link.state(link)

    hub(link, conn, Proto.ack(0))
    refute_receive {:sent, ^conn, %{"t" => "events"}}, 150

    hub(link, conn, Proto.gap(0))
    assert_receive {:sent, ^conn, %{"t" => "events", "from_seq" => 1}}, 1_000

    hub(link, conn, Proto.ack(3))
    hub(link, conn, Proto.gap(3))
    assert_receive {:sent, ^conn, %{"t" => "events", "from_seq" => 4}}, 1_000
    assert %{acked: 3} = Link.state(link)
    assert {:ok, "3"} = EventStore.meta_get(c.store, "hub_acked_seq")
  end

  # live 12-09: the node had acked 1028550 (a false ack from before the id fix) while the hub held 1028549; the
  # hub's gap at its own position is below the node's ack, which the rewind above did not cover: stalled from 05:42Z
  test "a gap below the node's ack rewinds the stream to the hub's position", c do
    seed(c.store, 6)
    link = start_link!(c, page: 1)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0}))
    for s <- 1..4, do: assert_receive({:sent, ^conn, %{"t" => "events", "from_seq" => ^s}}, 1_000)

    hub(link, conn, Proto.ack(3))
    hub(link, conn, Proto.gap(1))
    assert_receive {:sent, ^conn, %{"t" => "events", "from_seq" => 2}}, 1_000
    assert %{acked: 1} = Link.state(link)
    assert {:ok, "1"} = EventStore.meta_get(c.store, "hub_acked_seq")
  end

  test "a proto nack stops the link for good", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.nack("proto"))
    assert_receive {:closed, ^conn}, 1_000
    assert %{phase: :stopped} = Link.state(link)
    refute_receive {:connect, _}, 250
  end

  test "a not_home nack parks the link until it is unparked", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.nack("not_home"))
    assert_receive {:closed, ^conn}, 1_000
    assert %{phase: :parked} = Link.state(link)
    refute_receive {:connect, _}, 250
    Link.unpark(link)
    assert_receive {:connected, _}, 1_000
  end

  test "an unsupported nack (the hub could not take the events) parks the link and tries again by itself", c do
    seed(c.store, 2)
    link = start_link!(c, unpark_ms: 100)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.nack("unsupported", "events refused: seq_conflict"))
    assert_receive {:closed, ^conn}, 1_000
    assert %{phase: :parked, nack: %{"reason" => "unsupported", "text" => "events refused" <> _}} = Link.state(link)
    assert_receive {:connected, _}, 1_000
  end

  test "a welcome while linked is a resync: the node resumes from the hub's position", c do
    seed(c.store, 5)
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 5}))
    assert %{phase: :synced, acked: 5} = Link.state(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 3, "resync" => true}))
    assert_receive {:sent, ^conn, %{"t" => "events", "from_seq" => 4, "events" => evs}}, 1_000
    assert Enum.map(evs, & &1["seq"]) == [4, 5]
    assert %{phase: :synced, acked: 3} = Link.state(link)
  end

  describe "live events" do
    test "a hub that does not say live in its welcome gets no live frames", c do
      link = start_link!(c)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0}))
      assert %{phase: :synced} = Link.state(link)
      LiveOut.relay("s1", %{"ev" => "text_delta", "text" => "early"})
      refute_receive {:sent, ^conn, %{"t" => "live"}}, 100
    end

    test "with live in the welcome the events go out, other event kinds and big ones do not", c do
      link = start_link!(c)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0, "live" => true}))
      assert %{phase: :synced} = Link.state(link)
      LiveOut.relay("s1", %{"ev" => "text_delta", "text" => "hel"})
      LiveOut.relay("s1", %{"ev" => "tool_done", "call_id" => "c1"})
      LiveOut.relay("s1", %{"ev" => "status", "x" => 1})

      LiveOut.relay("s1", %{
        "ev" => "tool_done",
        "call_id" => "c2",
        "out" => String.duplicate("x", 70_000)
      })

      assert_receive {:sent, ^conn, %{"t" => "live", "sid" => "s1", "ev" => %{"text" => "hel"}}}, 1_000
      assert_receive {:sent, ^conn, %{"t" => "live", "ev" => %{"call_id" => "c1"}}}, 1_000
      refute_receive {:sent, ^conn, %{"t" => "live"}}, 150
    end

    test "after a reconnect the hub has to say live again", c do
      link = start_link!(c)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0, "live" => true}))
      send(link, {:link_closed, conn, :gone})
      {conn2, _} = hello!(link)
      hub(link, conn2, Proto.welcome(@topic, %{"acked_seq" => 0}))
      LiveOut.relay("s1", %{"ev" => "text_delta", "text" => "x"})
      refute_receive {:sent, ^conn2, %{"t" => "live"}}, 150
    end
  end

  describe "blobs" do
    test "a blob attached while the link is down is kept on the node and reaches a hub that takes blobs", c do
      link = start_link!(c)
      {conn, _} = hello!(link)
      assert {:ok, sha} = Link.put_blob(link, "figure bytes", mime: "image/png")
      assert {:ok, "figure bytes"} = Polianka.Blobs.get(sha, store: c.store)
      id = "blob:" <> sha

      # an older hub (no "blobs" in the welcome) gets nothing, the frame stays queued
      hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0}))
      refute_receive {:sent, ^conn, %{"t" => "blob_put"}}, 150
      assert [%{"id" => ^id}] = Enum.filter(Outbox.pending(c.store), &(&1["t"] == "blob_put"))

      send(link, {:link_closed, conn, :gone})
      {conn2, _} = hello!(link)
      hub(link, conn2, Proto.welcome(@topic, %{"acked_seq" => 0, "blobs" => true}))
      assert_receive {:sent, ^conn2, %{"t" => "blob_put", "id" => ^id, "mime" => "image/png", "data" => data}}, 1_000
      assert Base.decode64!(data) == "figure bytes"

      hub(link, conn2, Proto.ack(nil, [id]))
      Polianka.TestWait.until(fn -> not Enum.any?(Outbox.pending(c.store), &(&1["id"] == id)) end)
    end

    test "while linked a new blob goes out at once", c do
      link = start_link!(c)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0, "blobs" => true}))
      assert %{phase: :synced} = Link.state(link)
      {:ok, sha} = Link.put_blob(link, "plot")
      assert_receive {:sent, ^conn, %{"t" => "blob_put", "sha256" => ^sha, "data" => _}}, 1_000
    end
  end

  test "the hub appends through the node: the node numbers the events and answers with the seqs", c do
    seed(c.store, 2)
    link = start_link!(c)
    {conn, h} = hello!(link)
    assert h["caps"] == ["append", "ask", "records/1", "records/1:message"]

    hub(
      link,
      conn,
      Proto.append("a1", [%{"id" => "hubev", "type" => "command.created", "node" => "hub", "payload" => %{}}])
    )

    assert_receive {:sent, ^conn, %{"t" => "appended", "id" => "a1", "seqs" => [3]}}, 1_000
    assert {:ok, [%{"id" => "hubev", "seq" => 3}]} = EventStore.read(c.store, @topic, 2, 10)
  end

  test "an append the node cannot take is answered with the error", c do
    link = start_link!(c, append_fun: fn _ -> {:error, :boom} end)
    {conn, _} = hello!(link)

    hub(
      link,
      conn,
      Proto.append("a2", [%{"id" => "x", "type" => "command.created", "node" => "hub", "payload" => %{}}])
    )

    assert_receive {:sent, ^conn, %{"t" => "appended", "id" => "a2", "error" => "{:error, :boom}"}}, 1_000
  end

  test "the hub asks about the copy: the node answers from its store", c do
    seed(c.store, 3)
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.ask("k1", "copy_ids", %{"from" => 0, "to" => 3}))

    assert_receive {:sent, ^conn,
                    %{"t" => "answer", "id" => "k1", "result" => %{"rows" => [[1, "e1"], [2, "e2"], [3, "e3"]]}}},
                   1_000

    hub(link, conn, Proto.ask("k2", "what", %{}))
    assert_receive {:sent, ^conn, %{"t" => "answer", "id" => "k2", "error" => _}}, 1_000
  end

  test "the node asks the hub once synced and gets the answer back by id", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    assert {:error, :down} = Link.ask(link, "records_since", %{}, 500)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0, "ask" => true}))
    assert %{phase: :synced} = Link.state(link)
    task = Task.async(fn -> Link.ask(link, "records_since", %{"cursor" => 0}, 2_000) end)
    assert_receive {:sent, ^conn, %{"t" => "ask", "id" => id, "q" => "records_since"}}, 1_000
    hub(link, conn, Proto.answer(id, {:ok, %{"records" => [], "cursor" => 0}}))
    assert {:ok, %{"records" => [], "cursor" => 0}} = Task.await(task)
    assert {:error, :timeout} = Link.ask(link, "records_since", %{}, 100)
  end

  test "a hub that does not welcome with ask gets no questions: :no_cap", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0}))
    assert %{phase: :synced} = Link.state(link)
    assert :no_cap = Link.ask(link, "records_pull", %{}, 500)
    refute_receive {:sent, ^conn, %{"t" => "ask"}}, 100
  end

  test "a question pending when the conn drops is answered :down at once", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0, "ask" => true}))
    task = Task.async(fn -> Link.ask(link, "records_pull", %{}, 30_000) end)
    assert_receive {:sent, ^conn, %{"t" => "ask"}}, 1_000
    send(link, {:link_closed, conn, :tcp_closed})
    assert {:error, :down} = Task.await(task, 1_000)
  end

  test "a hub run goes to core as an ask; not synced or no link process means not sent", c do
    frame = %{"t" => "tool_req", "req_id" => "hub-run-x1", "tool" => "_hub_run", "args" => %{"name" => "deploy"}}
    assert {:error, :not_sent} = Link.tool_req(:no_such_link, frame, 500)
    link = start_link!(c)
    {conn, _} = hello!(link)
    assert {:error, :not_sent} = Link.tool_req(link, frame, 500)
    refute_receive {:sent, ^conn, %{"t" => "ask"}}, 100
    hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0, "ask" => true}))
    task = Task.async(fn -> Link.tool_req(link, frame, 2_000) end)
    assert_receive {:sent, ^conn, %{"t" => "ask", "id" => id, "q" => "hub_run", "args" => ^frame}}, 1_000
    res = %{"t" => "tool_res", "req_id" => "hub-run-x1", "ok" => true, "details" => %{"state" => "done"}}
    hub(link, conn, Proto.answer(id, {:ok, res}))
    assert {:ok, ^res} = Task.await(task)

    status = %{frame | "tool" => "_hub_run_status"}
    task = Task.async(fn -> Link.tool_req(link, status, 2_000) end)
    assert_receive {:sent, ^conn, %{"t" => "ask", "id" => id2, "q" => "hub_run_status"}}, 1_000
    hub(link, conn, Proto.answer(id2, {:error, "unknown question"}))
    assert {:ok, %{"ok" => false, "text" => text}} = Task.await(task)
    assert text =~ "unknown question"

    task = Task.async(fn -> Link.tool_req(link, frame, 30_000) end)
    assert_receive {:sent, ^conn, %{"t" => "ask"}}, 1_000
    send(link, {:link_closed, conn, :tcp_closed})
    assert {:error, :lost} = Task.await(task, 1_000)
  end

  test "a lost connection is retried with a backoff", c do
    link = start_link!(c)
    {conn, _} = hello!(link)
    :atomics.put(c.refuse, 1, 1)
    send(link, {:link_closed, conn, :tcp_closed})
    assert_receive {:connect, _}, 1_000
    assert_receive {:connect, _}, 1_000
    :atomics.put(c.refuse, 1, 0)
    assert_receive {:connected, conn2}, 1_000
    assert conn2 != conn
    assert_receive {:sent, ^conn2, %{"t" => "hello"}}, 1_000
  end

  test "status goes out when it changes and at most once a second", c do
    n = :counters.new(1, [])

    status = fn ->
      :counters.add(n, 1, 1)
      %{"sessions" => :counters.get(n, 1)}
    end

    link = start_link!(c, status_fun: status)
    {conn, _} = hello!(link)
    hub(link, conn, Proto.welcome(@topic))
    assert_receive {:sent, ^conn, %{"t" => "status", "sessions" => _}}, 1_000
    refute_receive {:sent, ^conn, %{"t" => "status"}}, 600
    assert_receive {:sent, ^conn, %{"t" => "status"}}, 1_500
  end

  describe "commands" do
    test "a command is applied once, recorded as events and answered; a repeat is answered from the memo", c do
      me = self()
      link = start_link!(c, apply_fun: fn cmd -> send(me, {:applied, cmd}) && {:ok, %{"done" => true}} end)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic))
      cmds(link, conn, [%{"id" => "c1", "cmd" => %{"op" => "ping"}}])
      assert_receive {:applied, %{"op" => "ping"}}, 1_000
      assert_receive {:sent, ^conn, %{"t" => "cmd_result", "cmd_id" => "c1", "status" => "delivered"}}, 1_000

      cmds(link, conn, [%{"id" => "c1", "cmd" => %{"op" => "ping"}}])
      assert_receive {:sent, ^conn, %{"t" => "cmd_result", "cmd_id" => "c1"}}, 1_000
      refute_receive {:applied, _}, 200

      {:ok, rows} = EventStore.read(c.store, @topic, 0, 50)
      assert Enum.map(rows, & &1["type"]) == ["command.created", "command.result"]
      assert [%{"payload" => %{"id" => "c1", "status" => "pending"}}, %{"payload" => %{"cmd_id" => "c1"}}] = rows
    end

    test "the node's command.created copy never shares an event id with the hub's command log of the same command", c do
      me = self()
      link = start_link!(c, apply_fun: fn cmd -> send(me, {:applied, cmd}) && {:ok, 1} end)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic))
      cmds(link, conn, [%{"id" => "c1", "cmd" => %{"op" => "ping"}}])
      assert_receive {:sent, ^conn, %{"t" => "cmd_result", "cmd_id" => "c1"}}, 1_000

      {:ok, [created | _]} = EventStore.read(c.store, @topic, 0, 50)
      hub_copy = Polianka.EdgeLink.CmdLog.created(%{"edge" => "t:" <> @topic, "id" => "c1"})
      assert created["id"] == "node-cmd-c1"
      refute created["id"] == hub_copy["id"]
    end

    test "an expired command is answered expired and never applied", c do
      me = self()
      link = start_link!(c, apply_fun: fn cmd -> send(me, {:applied, cmd}) && {:ok, 1} end)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic))
      cmds(link, conn, [%{"id" => "c2", "cmd" => %{}, "expires_at" => 1}])
      assert_receive {:sent, ^conn, %{"t" => "cmd_result", "cmd_id" => "c2", "status" => "expired"}}, 1_000
      refute_receive {:applied, _}, 200
    end

    test "a failing or raising command is answered failed", c do
      link =
        start_link!(c, apply_fun: fn %{"op" => op} -> if op == "raise", do: raise("boom"), else: {:error, "no"} end)

      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic))
      cmds(link, conn, [%{"id" => "c3", "cmd" => %{"op" => "x"}}, %{"id" => "c4", "cmd" => %{"op" => "raise"}}])
      assert_receive {:sent, ^conn, %{"cmd_id" => "c3", "status" => "failed", "result" => "no"}}, 1_000
      assert_receive {:sent, ^conn, %{"cmd_id" => "c4", "status" => "failed", "result" => "boom"}}, 1_000
    end

    test "an answer finished while offline is replayed after the reconnect and dropped once acked", c do
      me = self()

      apply = fn _ ->
        send(me, {:running, self()})

        receive do
          :go -> {:ok, 1}
        end
      end

      link = start_link!(c, apply_fun: apply)
      {conn, _} = hello!(link)
      hub(link, conn, Proto.welcome(@topic))
      cmds(link, conn, [%{"id" => "c5", "cmd" => %{}}])
      assert_receive {:running, task}, 1_000
      send(link, {:link_closed, conn, :gone})
      assert_receive {:closed, ^conn}, 1_000
      send(task, :go)
      assert_receive {:connected, conn2}, 1_000
      assert_receive {:sent, ^conn2, %{"t" => "hello"}}, 1_000
      hub(link, conn2, Proto.welcome(@topic))
      assert_receive {:sent, ^conn2, %{"t" => "cmd_result", "cmd_id" => "c5", "status" => "delivered"}}, 1_000
      hub(link, conn2, Proto.ack(0, ["res:c5"]))
      assert %{acked: 0} = Link.state(link)
      assert Enum.all?(Outbox.pending(c.store), &(&1["id"] != "res:c5"))
    end
  end

  describe "smoke mode" do
    test "says hello and nothing else: no register, no events, no commands, nothing written", c do
      seed(c.store, 3)
      before = EventStore.read(c.store, @topic, 0, 50)
      me = self()
      link = start_link!(c, mode: :smoke, apply_fun: fn cmd -> send(me, {:applied, cmd}) && {:ok, 1} end)
      {conn, h} = hello!(link)
      assert h["mode"] == "smoke"
      hub(link, conn, Proto.welcome(@topic, %{"acked_seq" => 0}))
      cmds(link, conn, [%{"id" => "c1", "cmd" => %{}}])
      refute_receive {:sent, ^conn, _}, 400
      refute_receive {:applied, _}, 100
      assert %{phase: :synced} = Link.state(link)
      assert Outbox.pending(c.store) == []
      assert EventStore.read(c.store, @topic, 0, 50) == before
      refute match?({:ok, v} when is_binary(v), EventStore.meta_get(c.store, "hub_acked_seq"))
    end
  end

  defp cmds(link, conn, list), do: hub(link, conn, Proto.cmds(list))
end
