Code.require_file("support/ws_client.exs", __DIR__)

defmodule Polianka.TopicTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic
  alias Polianka.Topic.Ingest
  alias Polianka.TopicTest.WsClient

  @token "tok-e2e-ws"
  @host "e2e-ws"

  setup_all do
    unless Process.whereis(Polianka.Topics), do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    dir = Path.join(System.tmp_dir!(), "pe_topic_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :topic_test_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    Application.put_env(:polianka, PoliankaWeb.ExtSocket, hello_timeout_ms: 300, ping_ms: 15_000, idle_timeout_ms: 60_000)
    Application.put_env(:polianka, :ext_hosts, %{@token => @host})
    Polianka.Topic.HostAuth.reload()

    {:ok, bandit} = start_supervised({Bandit, plug: PoliankaWeb.ExtSocket, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    {:ok, port: port}
  end

  setup ctx do
    topic = "t_#{ctx.test |> to_string() |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 12)}"
    {:ok, topic: topic}
  end

  defp hello(topic, extra) do
    Map.merge(
      %{"t" => "hello", "proto" => 2, "token" => @token, "host" => @host, "hostname" => "box", "gen" => "g1",
        "topic" => %{"id" => topic, "root_session" => "s_root", "title" => "T"}, "last_acked_seq" => 0},
      extra
    )
  end

  defp connect(port, topic, extra \\ %{}) do
    {:ok, c} = WsClient.connect(port)
    WsClient.send_json(c, hello(topic, extra))
    {w, c} = WsClient.recv_t(c, "welcome")
    assert %{"t" => "welcome"} = w
    {w, c}
  end

  defp ev(topic, seq, type \\ "session.status", payload \\ %{"status" => "idle"}) do
    %{"t" => "event",
      "event" => %{"id" => "e_#{topic}_#{seq}", "seq" => seq, "topic" => topic, "node" => "s_root", "gen" => "g1",
        "ts" => "2026-01-01T00:00:00Z", "type" => type, "v" => 2, "payload" => payload}}
  end

  defp events(topic) do
    {:ok, l} = Polianka.EventStore.read(:topic_test_store, topic, 0, 10_000)
    l
  end

  defp restart_topic(topic) do
    old = Topic.whereis(topic)
    :ok = GenServer.stop(old, :simulated_crash)
    eventually(fn -> pid = Topic.whereis(topic); is_pid(pid) and pid != old end)
  end

  defp op_with(q) do
    Polianka.Protocol.Generated.ops() |> Enum.find(fn {_, m} -> m.q == q end) |> elem(0)
  end

  defp eventually(f, n \\ 50) do
    if f.() do
      true
    else
      if n == 0, do: flunk("condition not met"), else: (Process.sleep(20); eventually(f, n - 1))
    end
  end

  # ------------------------------------------------------------------ Ingest

  test "ingest acks the contiguous high and declares old gaps" do
    s = Ingest.new() |> Ingest.note(1, 0) |> Ingest.note(2, 0) |> Ingest.note(4, 0) |> Ingest.note(2, 0)
    assert Ingest.contiguous_high(s) == 2
    assert {^s, nil} = Ingest.declare_gap(s, 10, 1000)
    {s, gap} = Ingest.declare_gap(s, 1000, 1000)
    assert gap == {3, 3}
    assert Ingest.contiguous_high(s) == 4
    assert s.gap_since == nil
  end

  defmodule FakePresence do
    def views, do: Agent.get(__MODULE__, & &1)
  end

  defmodule FakeProj do
    def rows(rows, table), do: Map.get(rows, table, [])
  end

  test "audit #16: input.delivered/control.applied set commands.delivered; welcome lists watched nodes", %{port: port, topic: t} do
    {:ok, _} = Agent.start_link(fn -> %{{"s_root", "chat"} => %{}, {"s_other_topic", "chat"} => %{}} end, name: FakePresence)
    Application.put_env(:polianka, :presence, FakePresence)
    on_exit(fn -> Application.delete_env(:polianka, :presence) end)
    {_, c} = connect(port, t)
    WsClient.send_json(c, ev(t, 1, "session.created", %{"session" => %{"id" => "s_root", "topic" => t}}))
    {%{"seq" => 1}, c} = WsClient.recv_t(c, "ack")
    {:ok, cmd} = Topic.command(t, %{op: "kill", node: "s_root", args: %{"node" => "s_root"}})
    {%{"id" => cid}, c} = WsClient.recv_t(c, "cmd")
    WsClient.send_json(c, ev(t, 2, "input.delivered", %{"cmd_id" => cid, "node" => "s_root", "how" => "prompt"}))
    {%{"seq" => 2}, _c} = WsClient.recv_t(c, "ack")
    assert {:ok, %{"delivered" => %{"cmd_id" => ^cid, "how" => "prompt"}}} = Topic.get_command(t, cmd["id"])
    {w, _} = connect(port, t, %{"gen" => "g2"})
    assert "s_root" in w["watched"] and "s_other_topic" not in w["watched"]
  end

  # the edge marks a steer "queued" when jcode is in a tool call and nothing later said it was taken in, so
  # the web bubble read "queued · waiting for the agent's tool call to finish" for good
  test "a user event with the command id marks a queued command injected, and a late queued mark does not undo it", %{port: port, topic: t} do
    {_, c} = connect(port, t)
    WsClient.send_json(c, ev(t, 1, "session.created", %{"session" => %{"id" => "s_root", "topic" => t}}))
    {%{"seq" => 1}, c} = WsClient.recv_t(c, "ack")
    {:ok, cmd} = Topic.command(t, %{op: "kill", node: "s_root", args: %{"node" => "s_root"}})
    {%{"id" => cid}, c} = WsClient.recv_t(c, "cmd")
    WsClient.send_json(c, ev(t, 2, "input.delivered", %{"cmd_id" => cid, "node" => "s_root", "how" => "queued"}))
    {%{"seq" => 2}, c} = WsClient.recv_t(c, "ack")
    assert {:ok, %{"delivered" => %{"how" => "queued"}}} = Topic.get_command(t, cmd["id"])
    WsClient.send_json(c, ev(t, 3, "user", %{"cmd_id" => cid, "text" => "hi"}))
    {%{"seq" => 3}, c} = WsClient.recv_t(c, "ack")
    assert {:ok, %{"delivered" => %{"how" => "injected"}}} = Topic.get_command(t, cmd["id"])
    WsClient.send_json(c, ev(t, 4, "input.delivered", %{"cmd_id" => cid, "node" => "s_root", "how" => "queued"}))
    {%{"seq" => 4}, _c} = WsClient.recv_t(c, "ack")
    assert {:ok, %{"delivered" => %{"how" => "injected"}}} = Topic.get_command(t, cmd["id"])
  end

  test "a command's delivery mark survives a topic restart", %{port: port, topic: t} do
    {_, c} = connect(port, t)
    WsClient.send_json(c, ev(t, 1, "session.created", %{"session" => %{"id" => "s_root", "topic" => t}}))
    {%{"seq" => 1}, c} = WsClient.recv_t(c, "ack")
    {:ok, cmd} = Topic.command(t, %{op: "kill", node: "s_root", args: %{"node" => "s_root"}})
    {%{"id" => cid}, c} = WsClient.recv_t(c, "cmd")
    WsClient.send_json(c, ev(t, 2, "input.delivered", %{"cmd_id" => cid, "node" => "s_root", "how" => "queued"}))
    {%{"seq" => 2}, _c} = WsClient.recv_t(c, "ack")
    restart_topic(t)
    assert {:ok, %{"delivered" => %{"how" => "queued"}}} = Topic.get_command(t, cmd["id"])
  end

  test "audit #16: topic_state (archive.py) follows welcome only for an archived topic or archived sessions" do
    st = fn rows -> %{proj_mod: FakeProj, proj: rows, topic: "t1"} end
    assert Polianka.Topic.Server.topic_state(st.(%{"topics" => [%{"id" => "t1", "archived" => 0}]})) == nil
    assert %{"t" => "topic_state", "archived" => true, "archived_sessions" => []} =
             Polianka.Topic.Server.topic_state(st.(%{"topics" => [%{"id" => "t1", "archived" => 1}]}))
    assert %{"archived" => false, "archived_sessions" => ["a", "b"]} =
             Polianka.Topic.Server.topic_state(st.(%{"topics" => [], "sessions" => [%{"id" => "b", "archived_at" => "2"}, %{"id" => "a", "archived_at" => "1"}, %{"id" => "c"}]}))
  end

  # ------------------------------------------------------------------ Server

  test "hub appends fold into the projection and survive a restart", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)
    {:ok, [s1, s2]} = Topic.append(t, [%{type: "ledger.appended", payload: %{"entry" => %{"id" => "l1"}}}, %{"type" => "report.updated", "payload" => %{}}])
    assert s2 == s1 + 1
    assert [%{"type" => "ledger.appended", "origin" => "hub", "seq" => ^s1, "class" => _}, _] = events(t)

    pid = Topic.whereis(t)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    eventually(fn -> Topic.whereis(t) not in [nil, pid] end)
    assert length(events(t)) == 2
    assert {:ok, %{seq: ^s2}} = Topic.info(t)
  end

  test "calls on a missing topic return :no_topic" do
    assert {:error, :no_topic} = Topic.info("t_nope")
  end

  test "restart budget marks a crash-looping topic errored", %{topic: t} do
    for i <- 1..6, do: Topic.note_start(t, i)
    assert Topic.errored?(t)
    assert {:error, :errored} = Topic.ensure_started(t)
    Topic.clear_errored(t)
    assert {:ok, _} = Topic.ensure_started(t)
  end

  # ------------------------------------------------------------------ ExtSocket

  test "TS snapshot, streamed completion and solicited pull share a durable transcript", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    node = "s_transcript_#{t}"
    entry = fn id, text ->
      %{"entry_id" => id, "kind" => "user", "role" => "user", "text" => text,
        "ts" => "2026-01-01T00:00:00Z", "truncated" => false}
    end

    send_snapshot = fn entries ->
      WsClient.send_json(c, %{"t" => "snapshot", "node" => node, "session" => %{"id" => node}, "transcript_tail" => entries})
    end

    send_snapshot.([entry.("late", "snapshot")])
    WsClient.send_json(c, %{"t" => "stream", "node" => node, "ep" => "epoch", "seq" => 1,
      "ev" => %{"type" => "message_end", "entries" => [entry.("live", "streamed")]}})

    WsClient.send_json(c, put_in(ev(t, 1, "node.snapshot", %{"session" => %{"id" => node},
      "transcript_tail" => [entry.("live", "streamed"), entry.("final", "durable event")]}), ["event", "node"], node))
    {%{"seq" => 1}, c} = WsClient.recv_t(c, "ack")

    {:ok, cmd} = Topic.command(t, %{op: "transcript_pull", node: node, args: %{"node" => node, "since" => nil}})
    {%{"id" => cid, "op" => "transcript_pull"}, c} = WsClient.recv_t(c, "cmd")
    WsClient.send_json(c, %{"t" => "cmd_result", "id" => cid, "ok" => true,
      "data" => %{"entries" => [entry.("first", "pulled history")], "more" => true}})
    assert {:ok, %{"status" => "ok"}} = Topic.await_command(t, cmd["id"], 1_000)

    rows = Polianka.EventStore.Reader.entities(:topic_test_store, "transcript_entry", node)
    assert [{"first", 0}, {"late", 1}, {"live", 2}, {"final", 3}] ==
      rows |> Enum.map(fn {_, row} -> {row["entry_id"], row["ord"]} end) |> Enum.sort_by(&elem(&1, 1))
    assert %{"body" => %{"text" => "pulled history"}} =
      Polianka.EventStore.Reader.entity_get(:topic_test_store, "transcript_entry", "#{node}/first")

    {_, foreign} = connect(port, t <> "_foreign", %{"topic" => %{"id" => t <> "_foreign", "root_session" => "s_foreign"}})
    WsClient.send_json(foreign, %{"t" => "stream", "node" => node,
      "ev" => %{"type" => "message_end", "entries" => [entry.("first", "foreign overwrite")]}})
    WsClient.send_json(foreign, %{"t" => "ping"})
    {%{}, _} = WsClient.recv_t(foreign, "pong")
    assert %{"body" => %{"text" => "pulled history"}} =
      Polianka.EventStore.Reader.entity_get(:topic_test_store, "transcript_entry", "#{node}/first")

    assert {:ok, [[_, _, _, plan]]} = Polianka.EventStore.Reader.q(:topic_test_store,
      "EXPLAIN QUERY PLAN " <> Polianka.Topic.Transcript.owner_query(), [node], 5_000)
    assert plan =~ "USING INDEX events_node"
  end

  test "hello failures close with the hub's codes", %{topic: t, port: port} do
    for {extra, code} <- [{%{"proto" => 9}, 4003}, {%{"token" => "bad"}, 4002}, {%{"host" => "other"}, 4002},
                          {%{"topic" => %{"id" => "x_1"}}, 4000}] do
      {:ok, c} = WsClient.connect(port)
      WsClient.send_json(c, hello(t, extra))
      assert {{:close, ^code, _}, _} = WsClient.recv(c)
    end

    {:ok, c} = WsClient.connect(port)
    WsClient.send_text(c, "not json")
    assert {{:close, 4000, "bad_frame"}, _} = WsClient.recv(c)

    {:ok, c} = WsClient.connect(port)
    assert {{:close, 1001, "hello_timeout"}, _} = WsClient.recv(c, 2_000)
  end

  test "50: hello notes the newest ext_live in the store meta", %{topic: t, port: port} do
    {_w, _c} = connect(port, t, %{"ext_release" => "old1234", "root_mode" => "release", "ext_live" => "new5678"})
    assert Polianka.EventStore.meta_get(:topic_test_store, "ext_live") == {:ok, "new5678"}
    assert {:ok, at} = Polianka.EventStore.meta_get(:topic_test_store, "ext_live_at")
    assert is_binary(at)
    assert [%{"payload" => %{"ext_release" => "old1234"}}] = events(t)
  end

  test "90/103: the commands query lists a session's pending commands, newest first", %{topic: t, port: port} do
    {_w, _c} = connect(port, t)
    {:ok, c1} = Topic.command(t, %{"op" => "kill", "node" => "s_root", "args" => %{"node" => "s_root"}})
    {:ok, _} = Topic.command(t, %{"op" => "kill", "node" => "s_other", "args" => %{"node" => "s_other"}})
    assert {:ok, %{"commands" => [c]}} = Topic.call(t, {:query, "commands", %{"node" => "s_root"}}, 5_000)
    assert c["id"] == c1["id"] and c["op"] == "kill"
    assert {:ok, %{"commands" => all}} = Topic.call(t, {:query, "commands", %{"status" => ["all"]}}, 5_000)
    assert length(all) == 2
  end

  test "commands query keeps idem_key and finds a finished command by id or idem_key", %{topic: t, port: port} do
    {_w, _c} = connect(port, t)
    {:ok, c1} = Topic.command(t, %{"op" => "kill", "node" => "s_root", "args" => %{"node" => "s_root"}, "idem_key" => "k-1"})
    {:ok, _} = Topic.command(t, %{"op" => "kill", "node" => "s_root", "args" => %{"node" => "s_root"}, "idem_key" => "k-2"})
    assert {:ok, %{"commands" => rows}} = Topic.call(t, {:query, "commands", %{"node" => "s_root", "status" => ["all"], "ids" => ["k-1"]}}, 5_000)
    assert [%{"id" => id, "idem_key" => "k-1"}] = rows
    assert id == c1["id"]
    assert {:ok, %{"commands" => [%{"id" => ^id}]}} = Topic.call(t, {:query, "commands", %{"status" => ["all"], "ids" => [id]}}, 5_000)
  end

  test "82: mark_seen stores the last seen rowid per session", %{topic: t, port: port} do
    {_w, _c} = connect(port, t)
    assert {:ok, %{"prev" => nil, "seen" => s1}} = Topic.call(t, {:mark_seen, "s_root"}, 5_000)
    assert {:ok, %{"prev" => ^s1}} = Topic.call(t, {:mark_seen, "s_root"}, 5_000)
    assert {:ok, %{"prev" => nil}} = Topic.call(t, {:mark_seen, "s_other"}, 5_000)
  end

  test "hello stores topic.hello, events are acked contiguously", %{topic: t, port: port} do
    {w, c} = connect(port, t)
    assert w["hub_seq_high"] == 0 and w["pending_commands"] == []
    assert [%{"type" => "topic.hello", "node" => "s_root", "gen" => "g1", "payload" => %{"host" => @host, "topic" => %{"host" => @host}}}] = events(t)

    WsClient.send_json(c, ev(t, 1))
    assert {%{"seq" => 1}, c} = WsClient.recv_t(c, "ack")
    WsClient.send_json(c, ev(t, 3))
    assert {%{"seq" => 1}, c} = WsClient.recv_t(c, "ack")
    WsClient.send_json(c, ev(t, 2))
    assert {%{"seq" => 3}, c} = WsClient.recv_t(c, "ack")
    # duplicate and wrong-topic events: no new rows
    WsClient.send_json(c, ev(t, 2))
    WsClient.send_json(c, ev("t_other", 4))
    assert {%{"seq" => 3}, _c} = WsClient.recv_t(c, "ack")
    ext = Enum.filter(events(t), &(&1["origin"] == "ext"))
    assert Enum.map(ext, & &1["id"]) == ["e_#{t}_1", "e_#{t}_3", "e_#{t}_2"]

    WsClient.send_json(c, %{"t" => "ping"})
    assert {%{"t" => "pong"}, _} = WsClient.recv_t(c, "pong")
  end

  test "commands: sent live, results wake waiters, queueable ones survive a reconnect", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    live = op_with(false)
    {:ok, cmd} = Topic.command(t, %{"op" => live, "args" => %{"x" => 1}, "actor" => "u"})
    assert cmd["status"] == "sent"
    {f, c} = WsClient.recv_t(c, "cmd")
    assert f["id"] == cmd["id"] and f["gen"] == "g1" and f["node"] == "s_root" and f["args"] == %{"x" => 1}

    waiter = Task.async(fn -> Topic.await_command(t, cmd["id"], 3_000) end)
    Process.sleep(50)
    WsClient.send_json(c, %{"t" => "cmd_result", "id" => cmd["id"], "ok" => true, "data" => %{"y" => 2}})
    assert {:ok, %{"status" => "ok", "data" => %{"y" => 2}}} = Task.await(waiter)

    # disconnect: hub topic.offline, non-queueable is refused while offline, queueable is queued
    WsClient.close(c)
    eventually(fn -> match?({:ok, %{connected: false}}, Topic.info(t)) end)
    assert %{"payload" => %{"reason" => "connection_lost"}} = Enum.find(events(t), &(&1["type"] == "topic.offline"))
    assert {:error, :offline_node} = Topic.command(t, %{"op" => live})
    q = op_with(true)
    {:ok, qc} = Topic.command(t, %{"op" => q, "args" => %{}})
    assert qc["status"] == "queued"

    {w, _c} = connect(port, t, %{"gen" => "g2"})
    assert [%{"id" => id, "gen" => nil}] = w["pending_commands"]
    assert id == qc["id"]
  end

  test "X7: a queued non-durable command that lapsed is dropped at reconnect with command.expired", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    WsClient.close(c)
    eventually(fn -> match?({:ok, %{connected: false}}, Topic.info(t)) end)
    q = Polianka.Protocol.Generated.ops() |> Enum.find(fn {_, m} -> m.q == true and m.d != true end) |> elem(0)
    {:ok, qc} = Topic.command(t, %{"op" => q, "args" => %{}})
    assert qc["status"] == "queued" and is_binary(qc["expires_at"])
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    :sys.replace_state(Topic.whereis(t), fn st -> put_in(st.commands[qc["id"]]["expires_at"], past) end)

    {w, _c} = connect(port, t, %{"gen" => "g2"})
    assert w["pending_commands"] == []
    assert %{"payload" => %{"cmd" => id, "op" => ^q}} = Enum.find(events(t), &(&1["type"] == "command.expired"))
    assert id == qc["id"]
  end

  test "command acceptance and result survive topic process restart", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    attrs = %{op: "rpc", args: %{"rpc" => %{"type" => "prompt", "message" => "hi"}}, idem_key: "restart"}
    assert {:ok, %{"id" => id, "status" => "sent"}} = Topic.command(t, attrs)
    assert {%{"id" => ^id}, c} = WsClient.recv_t(c, "cmd")
    restart_topic(t)
    WsClient.close(c)

    {w, c} = connect(port, t, %{"gen" => "g2"})
    assert [%{"id" => ^id}] = w["pending_commands"]
    assert {:ok, %{"id" => ^id}} = Topic.command(t, attrs)
    WsClient.send_json(c, %{"t" => "cmd_result", "id" => id, "ok" => true})
    assert {:ok, %{"status" => "ok"}} = Topic.await_command(t, id, 1_000)
    restart_topic(t)
    WsClient.close(c)

    {w, c} = connect(port, t, %{"gen" => "g3"})
    assert w["pending_commands"] == []
    assert {:ok, %{"id" => ^id, "status" => "ok"}} = Topic.command(t, attrs)
    WsClient.close(c)
  end

  test "a new connection supersedes the old one; a different host conflicts", %{topic: t, port: port} do
    {_, c1} = connect(port, t)
    {_, _c2} = connect(port, t, %{"gen" => "g2"})
    assert {{:close, 4001, "superseded"}, _} = WsClient.recv(c1)
    # the superseded close does not mark the topic offline
    Process.sleep(50)
    refute Enum.any?(events(t), &(&1["type"] == "topic.offline"))

    Application.put_env(:polianka, :ext_hosts, %{@token => @host, "tok2" => "h2"})
    Polianka.Topic.HostAuth.reload()
    {:ok, c3} = WsClient.connect(port)
    WsClient.send_json(c3, hello(t, %{"token" => "tok2", "host" => "h2"}))
    assert {{:close, 4004, "topic_host_conflict"}, _} = WsClient.recv(c3)
  end

  test "ext topic.offline suppresses the hub one; bye reason; snapshots dedupe", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    snap = %{"t" => "snapshot", "session" => %{"id" => "s_root", "status" => "idle"}, "transcript_tail" => []}
    WsClient.send_json(c, snap)
    WsClient.send_json(c, snap)
    WsClient.send_json(c, Map.put(snap, "transcript_tail", [%{"x" => 1}]))
    eventually(fn -> length(Enum.filter(events(t), &(&1["type"] == "node.snapshot"))) == 2 end)
    assert %{"origin" => "snapshot", "class" => "control", "node" => "s_root"} = Enum.find(events(t), &(&1["type"] == "node.snapshot"))

    WsClient.send_json(c, ev(t, 1, "topic.offline", %{"reason" => "shutdown"}))
    {_, c} = WsClient.recv_t(c, "ack")
    WsClient.send_json(c, %{"t" => "bye", "reason" => "quit"})
    WsClient.close(c)
    eventually(fn -> match?({:ok, %{connected: false}}, Topic.info(t)) end)
    assert [%{"origin" => "ext"}] = Enum.filter(events(t), &(&1["type"] == "topic.offline"))

    {_, c} = connect(port, t)
    WsClient.send_json(c, %{"t" => "bye", "reason" => "quit"})
    WsClient.close(c)
    eventually(fn -> length(Enum.filter(events(t), &(&1["type"] == "topic.offline"))) == 2 end)
    assert %{"origin" => "hub", "payload" => %{"reason" => "quit"}} = List.last(Enum.filter(events(t), &(&1["type"] == "topic.offline")))
  end

  test "blob upload: offer, want, chunks, have; oversize frames close 4005", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    data = :crypto.strong_rand_bytes(3000)
    shab = :crypto.hash(:sha256, data)
    sha = Base.encode16(shab, case: :lower)
    WsClient.send_json(c, %{"t" => "blob_offer", "sha256" => "sha256:" <> sha, "bytes" => 3000, "mime" => "image/png"})
    assert {%{"sha256" => ^sha, "offset" => 0}, c} = WsClient.recv_t(c, "blob_want")
    <<a::binary-1000, b::binary>> = data
    WsClient.send_binary(c, <<0::64>> <> shab <> a)
    WsClient.send_binary(c, <<1000::64>> <> shab <> b)
    assert {%{"sha256" => ^sha, "offset" => 3000}, c} = WsClient.recv_t(c, "blob_have")
    assert {:ok, ^data} = Polianka.Blobs.get(sha, store: :topic_test_store)
    WsClient.send_json(c, %{"t" => "blob_offer", "sha256" => sha, "bytes" => 3000})
    assert {%{"offset" => 3000}, c} = WsClient.recv_t(c, "blob_have")

    big = PoliankaWeb.Uploads.max_bytes() + 1
    WsClient.send_json(c, %{"t" => "blob_offer", "sha256" => String.duplicate("a", 64), "bytes" => big})
    assert {%{"offset" => -1, "reason" => "too_large"}, c} = WsClient.recv_t(c, "blob_want")

    WsClient.send_binary(c, <<0::64>> <> shab <> :binary.copy(<<0>>, 1_048_576 + 1))
    assert {{:close, 4005, "too_large"}, _} = WsClient.recv(c)
  end

  test "deleting a topic closes its connected root with 4006 (archive.py:195)", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    {:ok, _} = Topic.append(t, [%{"type" => "topic.deleted", "payload" => %{"name" => "x"}}])
    close = Enum.reduce_while(1..50, c, fn _, c ->
      case WsClient.recv(c) do
        {{:close, _, _} = f, _} -> {:halt, f}
        {_, c} -> {:cont, c}
      end
    end)
    assert close == {:close, 4006, "topic_deleted"}
  end

  test "a deleted topic (tombstone event) is refused with 4006", %{topic: t, port: port} do
    {:ok, _} = Topic.ensure_started(t)
    {:ok, _} = Topic.append(t, [%{"type" => "topic.deleted", "payload" => %{"name" => "x"}}])
    {:ok, c} = WsClient.connect(port)
    WsClient.send_json(c, hello(t, %{}))
    assert {{:close, 4006, "topic_deleted"}, _} = WsClient.recv(c)

    # survives a restart (replayed from the store)
    pid = Topic.whereis(t)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    eventually(fn -> Topic.whereis(t) not in [nil, pid] end)
    {:ok, c} = WsClient.connect(port)
    WsClient.send_json(c, hello(t, %{}))
    assert {{:close, 4006, "topic_deleted"}, _} = WsClient.recv(c)
  end

  test "H41: ext events for a deleted topic are refused, not appended", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)
    {:ok, _} = Topic.append(t, [%{"type" => "topic.deleted", "payload" => %{"name" => "x"}}])
    assert {:error, :topic_deleted} = Topic.call(t, {:ext_events, self(), [%{"type" => "x"}]}, 5_000)
  end

  test "query frames: inbox, stale_topics, seen; others not_supported", %{topic: t, port: port} do
    {_, c} = connect(port, t)
    q = fn c, id, op, args ->
      WsClient.send_json(c, %{"t" => "query", "id" => id, "op" => op, "args" => args})
      WsClient.recv_t(c, "query_result")
    end

    {r, c} = q.(c, "q1", "inbox", %{"scope" => "topic", "state" => "open"})
    assert %{"id" => "q1", "ok" => true, "data" => %{"items" => []}} = r
    {r, c} = q.(c, "q2", "stale_topics", %{"live" => "1.2.3"})
    # the connected topic hasn't reported release 1.2.3, so it is listed as stale
    assert %{"ok" => true, "data" => %{"live" => "1.2.3", "topics" => [%{"id" => ^t}]}} = r
    {r, c} = q.(c, "q3", "seen", %{"node" => "s_root"})
    assert %{"ok" => true, "data" => %{"ok" => true}} = r
    {r, c} = q.(c, "q4", "inbox", %{"scope" => "bogus"})
    assert %{"ok" => false, "error" => "invalid_args"} = r
    {r, c} = q.(c, "q5", "audit", %{})
    assert %{"ok" => false, "error" => "not_supported"} = r
    # audit rows: digest / metrics / ledger / search answer instead of not_supported
    {r, c} = q.(c, "q6", "metrics", %{"names" => ["cost"]})
    assert %{"ok" => true, "data" => %{"scope" => "topic:" <> _, "days" => %{"days" => days}, "cost" => _}} = r
    assert length(days) == 14
    {r, c} = q.(c, "q7", "ledger", %{"since" => "0"})
    assert %{"ok" => true, "data" => %{"entries" => _, "cursor" => _}} = r
    {r, c} = q.(c, "q8", "digest", %{})
    refute r["error"] == "not_supported"
    {r, _} = q.(c, "q9", "search", %{"query" => "x"})
    refute r["error"] == "not_supported"
  end

  defmodule DownStore do
    @moduledoc "A store that is still starting: every read fails."
    def checkpoint_get(_, _), do: nil
    def read(_, _, _, _), do: {:error, :timeout}
    def checkpoint_put(_, _, _, _), do: raise("must not checkpoint")
  end

  defmodule CkptDownStore do
    def checkpoint_get(_, _), do: {:error, :starting}
    def read(_, _, _, _), do: {:ok, []}
  end

  test "S4: a store read error at replay is an init failure, never an empty stream", %{topic: topic} do
    cfg = Application.get_env(:polianka, Polianka.Topic)
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, cfg) end)
    Process.flag(:trap_exit, true)

    for mod <- [DownStore, CkptDownStore] do
      Application.put_env(:polianka, Polianka.Topic, Keyword.put(cfg, :store, mod))
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:store_unavailable, _}} = Polianka.Topic.Server.start_link(topic: topic <> inspect(mod))
        end)
      assert log =~ "replay failed"
    end
  end
end
