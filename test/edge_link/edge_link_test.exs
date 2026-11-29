defmodule Polianka.EdgeLinkTest do
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.EdgeLink.{Core, Client, WS}
  alias Polianka.Topic.HostAuth

  defmodule Proxy do
    @moduledoc "TCP proxy that can be cut (close everything, refuse) or blackholed (hold, forward nothing)."
    use GenServer
    def start_link(up), do: GenServer.start_link(__MODULE__, up)
    def port(p), do: GenServer.call(p, :port)
    def mode(p, m), do: GenServer.call(p, {:mode, m})

    def init(up) do
      {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      me = self()
      spawn_link(fn -> acc(l, me) end)
      {:ok, %{l: l, up: up, mode: :ok, pairs: []}}
    end

    defp acc(l, me) do
      case :gen_tcp.accept(l) do
        {:ok, s} ->
          :ok = :gen_tcp.controlling_process(s, me)
          send(me, {:new, s})
          acc(l, me)

        _ ->
          :ok
      end
    end

    def handle_call(:port, _, st), do: {:reply, elem(:inet.port(st.l), 1), st}

    def handle_call({:mode, m}, _, st) do
      if m != :ok,
        do:
          for(
            {a, b} <- st.pairs,
            do:
              m == :cut &&
                (
                  :gen_tcp.close(a)
                  :gen_tcp.close(b)
                )
          )

      {:reply, :ok, %{st | mode: m, pairs: if(m == :cut, do: [], else: st.pairs)}}
    end

    def handle_info({:new, s}, %{mode: :cut} = st),
      do:
        (
          :gen_tcp.close(s)
          {:noreply, st}
        )

    def handle_info({:new, s}, st) do
      {:ok, u} = :gen_tcp.connect(~c"127.0.0.1", st.up, [:binary, active: true])
      :inet.setopts(s, active: true)
      {:noreply, %{st | pairs: [{s, u} | st.pairs]}}
    end

    def handle_info({:tcp, _, _}, %{mode: :blackhole} = st), do: {:noreply, st}

    def handle_info({:tcp, from, d}, st) do
      for {a, b} <- st.pairs do
        if a == from, do: :gen_tcp.send(b, d)
        if b == from, do: :gen_tcp.send(a, d)
      end

      {:noreply, st}
    end

    def handle_info({:tcp_closed, x}, st) do
      {gone, keep} = Enum.split_with(st.pairs, fn {a, b} -> a == x or b == x end)

      for {a, b} <- gone,
          do:
            (
              :gen_tcp.close(a)
              :gen_tcp.close(b)
            )

      {:noreply, %{st | pairs: keep}}
    end

    def handle_info(_, st), do: {:noreply, st}
  end

  setup ctx do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe-l2b-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "edge1", "tok2" => "edge2"})
    HostAuth.reload()

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    on_exit(fn -> File.rm_rf(dir) end)

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      HostAuth.reload()
    end)

    Map.merge(ctx, %{store: store, core: core, port: port, dir: dir})
  end

  defp client(ctx, port, extra \\ []) do
    name = :"cl_#{System.unique_integer([:positive])}"

    opts =
      [
        name: name,
        url: "ws://127.0.0.1:#{port}/ws/edge",
        token: "tok1",
        edge: "edge1",
        db: Path.join(ctx.dir, "edge.db"),
        ping_ms: 200,
        dead_ms: 1_000,
        backoff_ms: 50,
        backoff_max_ms: 300
      ] ++ extra

    {:ok, pid} = Client.start_link(opts)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    name
  end

  defp stop(c), do: GenServer.stop(c)

  defp until(f, ms \\ 10_000) do
    cond do
      f.() ->
        :ok

      ms <= 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        until(f, ms - 20)
    end
  end

  defp events(ctx, topic) do
    {:ok, evs} = EventStore.read(ctx.store, topic, 0, 100_000)
    evs
  end

  defp ev(n), do: %{"type" => "note", "payload" => %{"n" => n}}

  # raw websocket helpers
  defp raw(port) do
    {:ok, s, _} = WS.connect("ws://127.0.0.1:#{port}/ws/edge")
    s
  end

  defp send_j(s, f), do: :ok = WS.send_frame(s, :text, JSON.encode!(f))

  defp recv_j({mod, sock} = s, buf \\ "") do
    case WS.decode(buf) do
      {[{:text, d} | _], _, _} ->
        JSON.decode!(d)

      {[{:close, <<code::16, r::binary>>} | _], _, _} ->
        {:closed, code, r}

      _ ->
        case mod.recv(sock, 0, 5_000) do
          {:ok, d} -> recv_j(s, buf <> d)
          e -> e
        end
    end
  end

  defp hello(s, extra \\ %{}),
    do: send_j(s, Map.merge(%{"t" => "hello", "proto" => 2, "token" => "tok1", "edge" => "edge1"}, extra))

  # ---------------------------------------------------------------- auth

  test "hello required, pairing token checked, proto current or previous", ctx do
    s = raw(ctx.port)
    send_j(s, %{"t" => "evs", "items" => []})
    assert {:closed, 4000, "hello_required"} = recv_j(s)

    s = raw(ctx.port)
    hello(s, %{"token" => "nope"})
    assert {:closed, 4002, "auth"} = recv_j(s)

    s = raw(ctx.port)
    hello(s, %{"token" => "tok2"})
    assert {:closed, 4002, "auth"} = recv_j(s), "token of another host"

    s = raw(ctx.port)
    v = Polianka.Protocol.proto_version()
    hello(s, %{"proto" => v - 2})
    assert {:closed, 4003, "proto_unsupported: edge " <> r} = recv_j(s)
    assert r =~ "core accepts #{v},#{v - 1}"

    for v <- PoliankaWeb.EdgeSocket.versions() do
      s = raw(ctx.port)
      hello(s, %{"proto" => v})
      assert %{"t" => "welcome", "ack" => 0, "proto" => ^v} = recv_j(s)
      WS.close(s)
    end
  end

  test "N-1: an edge on the previous proto links, keeps the negotiated version and works", ctx do
    v = Polianka.Protocol.proto_version()
    c = client(ctx, ctx.port, proto: v - 1)
    until(fn -> Client.status(c).up end)
    assert Client.status(c).proto == v - 1
    for i <- 1..5, do: Client.publish(c, "s1", "t1", ev(i))
    until(fn -> length(events(ctx, "t1")) == 5 end)
  end

  test "N-2: an edge two versions behind is refused with a clear reason", ctx do
    v = Polianka.Protocol.proto_version()
    c = client(ctx, ctx.port, proto: v - 2)
    until(fn -> (Client.status(c).banner || "") =~ "proto_unsupported" end)
    refute Client.status(c).up
    assert Client.status(c).banner =~ "core accepts #{v},#{v - 1}"
  end

  # ---------------------------------------------------------------- lazy blobs

  test "lazy blob: the event carries the hash, core fetches the bytes once, they match", ctx do
    c = client(ctx, ctx.port)
    until(fn -> Client.status(c).up end)
    bytes = :crypto.strong_rand_bytes(200_000)
    {:ok, ref} = Client.put_blob(c, bytes)
    assert ref["size"] == 200_000
    Client.publish(c, "s1", "t1", %{"type" => "attachment.added", "payload" => %{"blob" => ref}})
    until(fn -> length(events(ctx, "t1")) == 1 end)
    [e] = events(ctx, "t1")
    sha = e["payload"]["blob"]["sha256"]
    assert sha == :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    refute Polianka.Blobs.exists?(sha, store: ctx.store), "not pushed eagerly"

    # concurrent needs share one fetch
    tasks = for _ <- 1..5, do: Task.async(fn -> Core.fetch_blob("edge1", sha, core: ctx.core, timeout: 5_000) end)
    assert Enum.all?(Task.await_many(tasks, 10_000), &(&1 == {:ok, sha}))
    assert {:ok, ^bytes} = Polianka.Blobs.get(sha, store: ctx.store)
    assert {:ok, ^sha} = Core.fetch_blob("edge1", sha, core: ctx.core)

    # unknown blob: the edge answers an error; offline edge: refused at once
    missing = String.duplicate("ab", 32)
    assert {:error, {:edge, _}} = Core.fetch_blob("edge1", missing, core: ctx.core, timeout: 2_000)
    assert {:error, {:offline, "edge9"}} = Core.fetch_blob("edge9", missing, core: ctx.core)
  end

  test "lazy blob: a blob too big for one frame is refused with an error and the link stays up", ctx do
    c = client(ctx, ctx.port, host_id: "another-machine")
    until(fn -> Client.status(c).up end)
    {:ok, ref} = Client.put_blob(c, :crypto.strong_rand_bytes(12 * 1_048_576))
    sha = ref["sha256"]
    assert {:error, {:edge, msg}} = Core.fetch_blob("edge1", sha, core: ctx.core, timeout: 10_000)
    assert to_string(msg) =~ "too large"
    assert Client.status(c).up
  end

  test "lazy blob: an edge that never answers times out", ctx do
    s = raw(ctx.port)
    hello(s)
    assert %{"t" => "welcome"} = recv_j(s)
    sha = String.duplicate("cd", 32)
    assert {:error, :timeout} = Core.fetch_blob("edge1", sha, core: ctx.core, timeout: 300)
    assert %{"t" => "blob_get", "sha256" => ^sha} = recv_j(s)
  end

  # ---------------------------------------------------------------- delivery

  test "partition and reconnect: every event exactly once, in order, banner while cut", ctx do
    {:ok, px} = Proxy.start_link(ctx.port)
    c = client(ctx, Proxy.port(px))
    until(fn -> Client.status(c).up end)
    for i <- 1..50, do: Client.publish(c, "s1", "t1", ev(i))
    Proxy.mode(px, :blackhole)
    for i <- 51..120, do: Client.publish(c, "s1", "t1", ev(i))
    until(fn -> not Client.status(c).up end)
    assert Client.status(c).banner =~ "offline since"
    Proxy.mode(px, :cut)
    for i <- 121..150, do: Client.publish(c, "s1", "t1", ev(i))
    Process.sleep(300)
    Proxy.mode(px, :ok)
    until(fn -> Client.status(c).outbox == 0 and Client.status(c).up end)
    assert Enum.map(events(ctx, "t1"), & &1["payload"]["n"]) == Enum.to_list(1..150)
    assert Client.status(c).banner == nil
    assert Core.edges(ctx.core)["edge1"].up
    stop(c)
  end

  test "concurrent old and new connections of one edge: exactly once", ctx do
    items = for i <- 1..300, do: %{"seq" => i, "sid" => "s1", "topic" => "t1", "ev" => Map.put(ev(i), "id", "e#{i}")}

    socks =
      for _ <- 1..4,
          do:
            (
              s = raw(ctx.port)
              hello(s)
              %{"t" => "welcome"} = recv_j(s)
              s
            )

    # each connection replays overlapping windows at the same time
    tasks =
      for {s, k} <- Enum.with_index(socks) do
        Task.async(fn ->
          for chunk <- Enum.chunk_every(Enum.drop(items, k * 20), 25), do: send_j(s, %{"t" => "evs", "items" => chunk})
        end)
      end

    Enum.each(tasks, &Task.await/1)
    # the newest connection resends everything from 0
    s = raw(ctx.port)
    hello(s)
    %{"t" => "welcome"} = recv_j(s)
    send_j(s, %{"t" => "evs", "items" => items})
    until(fn -> length(events(ctx, "t1")) >= 300 end)
    Process.sleep(200)
    evs = events(ctx, "t1")
    assert Enum.map(evs, & &1["payload"]["n"]) == Enum.to_list(1..300)
    assert Enum.map(evs, & &1["seq"]) == Enum.to_list(1..300)
  end

  test "outbox is durable across an edge restart and drains once", ctx do
    c = client(ctx, 1)
    for i <- 1..40, do: Client.publish(c, "s1", "t1", ev(i))
    Client.flush(c)
    assert Client.status(c).outbox == 40
    stop(c)
    c = client(ctx, ctx.port)
    until(fn -> Client.status(c).outbox == 0 end)
    for i <- 41..45, do: Client.publish(c, "s1", "t1", ev(i))
    until(fn -> Client.status(c).outbox == 0 end)
    stop(c)
    c = client(ctx, ctx.port)
    until(fn -> Client.status(c).up end)
    Process.sleep(200)
    assert Enum.map(events(ctx, "t1"), & &1["payload"]["n"]) == Enum.to_list(1..45)
    stop(c)
  end

  test "deltas coalesced and relayed live, never stored; under lag deltas drop, finals never do; outbox bounded", ctx do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "node:s1")
    c = client(ctx, ctx.port)
    until(fn -> Client.status(c).up end)
    for i <- 1..500, do: Client.publish(c, "s1", "t1", %{"type" => "text_delta", "payload" => %{"text" => "w#{i} "}})
    Client.publish(c, "s1", "t1", %{"type" => "message", "final" => true})
    until(fn -> Client.status(c).outbox == 0 and length(events(ctx, "t1")) >= 1 end)
    evs = events(ctx, "t1")
    assert Enum.map(evs, & &1["type"]) == ["message"]
    deltas = collect_deltas("s1", "")
    assert deltas == Enum.map_join(1..500, &"w#{&1} ")
    stop(c)

    # offline with a small lag window
    c = client(ctx, 1, lag_rows: 10, cap: 30, db: Path.join(ctx.dir, "edge2.db"), edge: "edge1")

    for r <- 1..40 do
      for _ <- 1..3,
          do:
            Client.publish(c, "s2", "t2", %{
              "type" => "text_delta",
              "payload" => %{"text" => String.duplicate("x", 2_000)}
            })

      Client.publish(c, "s2", "t2", %{"type" => "final", "payload" => %{"r" => r}})
    end

    Client.flush(c)
    st = Client.status(c)
    assert st.dropped_deltas > 0
    assert st.outbox <= 40 + 10
    assert st.banner =~ "Outbox full"
    stop(c)
    c = client(ctx, ctx.port, db: Path.join(ctx.dir, "edge2.db"), edge: "edge1")
    until(fn -> Client.status(c).outbox == 0 end)
    finals = for e <- events(ctx, "t2"), e["type"] == "final", do: e["payload"]["r"]
    assert finals == Enum.to_list(1..40)
    stop(c)
  end

  # ---------------------------------------------------------------- commands, ownership, policy

  test "edges and owner answer from the mirror while the core is busy", ctx do
    c = client(ctx, ctx.port)
    until(fn -> Client.status(c).up end)
    assert :ok = EventStore.entity_put(ctx.store, "session_owner", "s9", "edge:edge1", %{"edge" => "edge1", "at" => 1})
    :sys.suspend(ctx.core)

    try do
      # a suspended writer answers none of its calls, the readers do not wait for it
      assert %{"edge1" => %{up: true}} = Core.edges(ctx.core)
      assert "edge1" = Core.owner("s9", ctx.core)
      assert nil == Core.owner("nobody", ctx.core)
    after
      :sys.resume(ctx.core)
    end

    assert {:ok, "pending"} = Core.command("edge1", "p2", %{"op" => "x"}, 60_000, ctx.core)
    assert %{"status" => "pending"} = Core.command_status("p2", ctx.core)
  end

  test "B154: a hung command handler is killed after the limit and the node runs its next command", ctx do
    Polianka.Config.put_test(:edge_cmd_timeout_ms, 150)
    me = self()

    c =
      client(ctx, ctx.port,
        command_handler: fn
          %{"op" => "hang"} ->
            send(me, {:hung, self()})
            Process.sleep(:infinity)

          cmd ->
            send(me, {:applied, cmd})
            "ok"
        end
      )

    until(fn -> Client.status(c).up end)
    {:ok, "pending"} = Core.command("edge1", "t1", %{"op" => "hang", "node" => "n1"}, 60_000, ctx.core)
    {:ok, "pending"} = Core.command("edge1", "t2", %{"op" => "next", "node" => "n1"}, 60_000, ctx.core)
    assert_receive {:hung, worker}, 2_000
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 3_000
    assert_receive {:applied, %{"op" => "next"}}, 3_000
    until(fn -> Core.command_status("t1", ctx.core)["status"] == "failed" end)
    assert Core.command_status("t1", ctx.core)["result"] =~ "timed out after 150 ms"
    stop(c)
  end

  test "commands: exactly once across redelivery; expired reported, not applied", ctx do
    me = self()

    c =
      client(ctx, ctx.port,
        command_handler: fn cmd ->
          send(me, {:applied, cmd})
          "ok"
        end
      )

    until(fn -> Client.status(c).up end)
    assert {:ok, "pending"} = Core.command("edge1", "k1", %{"op" => "abort", "sid" => "s1"}, 60_000, ctx.core)
    assert_receive {:applied, %{"op" => "abort"}}, 2_000
    until(fn -> Core.command_status("k1", ctx.core)["status"] == "applied" end)
    assert {:ok, "applied"} = Core.command("edge1", "k1", %{"op" => "abort"}, 60_000, ctx.core)
    # redelivery of the same key (lost ack): not applied again
    {pid, _} = :sys.get_state(ctx.core).conns["edge1"]
    item = %{"id" => "k1", "cmd" => %{"op" => "abort"}, "expires_at" => System.os_time(:millisecond) + 60_000}
    send(pid, {:edge_push, %{"t" => "cmds", "items" => [item]}})
    refute_receive {:applied, _}, 300

    # queued while the edge is down, expires before it returns
    stop(c)
    until(fn -> not Core.edges(ctx.core)["edge1"].up end)
    {:ok, "pending"} = Core.command("edge1", "k2", %{"op" => "abort", "sid" => "s1"}, 50, ctx.core)
    {:ok, "pending"} = Core.command("edge1", "k3", %{"op" => "nudge"}, 60_000, ctx.core)
    Process.sleep(100)

    c =
      client(ctx, ctx.port,
        command_handler: fn cmd ->
          send(me, {:applied, cmd})
          "ok"
        end
      )

    assert_receive {:applied, %{"op" => "nudge"}}, 3_000
    until(fn -> Core.command_status("k2", ctx.core)["status"] == "expired" end)
    refute_received {:applied, %{"op" => "abort"}}
    stop(c)
  end

  test "a slow command for one session does not hold back a message to another", ctx do
    me = self()

    h = fn cmd ->
      if cmd["node"] == "slow1",
        do:
          (
            send(me, {:started, cmd["node"]})

            receive do
              :go -> :ok
            after
              5_000 -> :ok
            end
          )

      send(me, {:applied, cmd})
      "ok"
    end

    c = client(ctx, ctx.port, command_handler: h)
    until(fn -> Client.status(c).up end)
    {:ok, _} = Core.command("edge1", "a1", %{"op" => "rpc", "node" => "slow1"}, 60_000, ctx.core)
    assert_receive {:started, "slow1"}, 2_000
    {:ok, _} = Core.command("edge1", "a2", %{"op" => "rpc", "node" => "fast2", "n" => 2}, 60_000, ctx.core)
    # the fast one is applied while the slow one is still running
    assert_receive {:applied, %{"node" => "fast2"}}, 2_000
    refute_received {:applied, %{"node" => "slow1"}}
    stop(c)
  end

  test "a client hot-loaded with the old command state (cmd_run nil) still runs commands", ctx do
    me = self()

    c =
      client(ctx, ctx.port,
        command_handler: fn cmd ->
          send(me, {:applied, cmd})
          "ok"
        end
      )

    until(fn -> Client.status(c).up end)
    :sys.replace_state(c, fn st -> %{st | cmd_run: nil} end)
    {:ok, _} = Core.command("edge1", "h1", %{"op" => "rpc", "node" => "s1"}, 60_000, ctx.core)
    assert_receive {:applied, %{"node" => "s1"}}, 2_000
    until(fn -> Core.command_status("h1", ctx.core)["status"] == "applied" end)
    assert Process.whereis(c)
    # and the old one-command tuple: when that command's process ends it is reported, the client carries on
    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    ref = Process.monitor(pid)
    :sys.replace_state(c, fn st -> %{st | cmd_run: {"gone", pid, ref}} end)
    # the monitor belongs to the test process in this setup, so deliver its DOWN to the client by hand
    send(c, {:DOWN, ref, :process, pid, :killed})
    {:ok, _} = Core.command("edge1", "h2", %{"op" => "rpc", "node" => "s2"}, 60_000, ctx.core)
    assert_receive {:applied, %{"node" => "s2"}}, 2_000
    assert Process.whereis(c)
    stop(c)
  end

  test "core refuses events for a session owned by another edge", ctx do
    s1 = raw(ctx.port)
    hello(s1)
    %{"t" => "welcome"} = recv_j(s1)
    send_j(s1, %{"t" => "evs", "items" => [%{"seq" => 1, "sid" => "s1", "topic" => "t1", "ev" => ev(1)}]})
    assert %{"t" => "ack", "seq" => 1, "nacks" => []} = recv_j(s1)
    s2 = raw(ctx.port)
    hello(s2, %{"token" => "tok2", "edge" => "edge2"})
    %{"t" => "welcome"} = recv_j(s2)
    send_j(s2, %{"t" => "evs", "items" => [%{"seq" => 1, "sid" => "s1", "topic" => "t1", "ev" => ev(2)}]})
    assert %{"t" => "ack", "seq" => 1, "nacks" => [%{"reason" => "not_owner"}]} = recv_j(s2)
    :ok = Core.transfer("s1", "edge2", ctx.core)
    send_j(s2, %{"t" => "evs", "items" => [%{"seq" => 2, "sid" => "s1", "topic" => "t1", "ev" => ev(3)}]})
    assert %{"t" => "ack", "seq" => 2, "nacks" => []} = recv_j(s2)
    assert Enum.map(events(ctx, "t1"), & &1["payload"]["n"]) == [1, 3]
  end

  test "policy snapshot persisted; fresh check needs core", ctx do
    :ok = Core.put_policy(%{"grants" => %{"push" => true}}, ctx.core)
    c = client(ctx, ctx.port)
    until(fn -> Client.policy(c) == %{"grants" => %{"push" => true}} end)
    assert {:ok, true} = Client.fresh_check(c, "push", %{})
    assert {:ok, false} = Client.fresh_check(c, "publish", %{})
    stop(c)
    c = client(ctx, 1)
    assert Client.policy(c)["grants"]["push"] == true
    assert {:error, :offline} = Client.fresh_check(c, "push", %{})
    stop(c)
  end

  defp collect_deltas(sid, acc) do
    receive do
      {:stream, ^sid, %{"ev" => "text_delta", "text" => t}} -> collect_deltas(sid, acc <> t)
    after
      500 -> acc
    end
  end

  test "Elixir-hosted session events through the link become transcript entries and live frames", ctx do
    sid = "s_native"
    Phoenix.PubSub.subscribe(Polianka.PubSub, "node:" <> sid)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "stream:t_native")
    c = client(ctx, ctx.port)
    until(fn -> Client.status(c).up end)
    link = &Client.publish(c, sid, "t_native", Polianka.Session.Server.link_event(&1))

    link.(%{
      "ev" => "user",
      "id" => "session_x:user:1",
      "session_id" => "session_x",
      "text" => "hello",
      "cmd_id" => "cmd-1"
    })

    link.(%{"ev" => "message_accepted", "id" => "session_x:accepted:0:", "session_id" => "session_x"})
    link.(%{"ev" => "text_delta", "session_id" => "session_x", "text" => "HISTORY: "})
    link.(%{"ev" => "text_delta", "session_id" => "session_x", "text" => "READY-1"})

    link.(%{
      "ev" => "text_done",
      "id" => "session_x:text:b906e7a099d6c9fa",
      "message_id" => "text-1",
      "session_id" => "session_x",
      "text" => "HISTORY: READY-1"
    })

    link.(%{
      "ev" => "tool_done",
      "id" => "session_x:tool_done:call_1",
      "call_id" => "call_1",
      "name" => "bash",
      "input" => %{"command" => "ls"},
      "output" => "a\nb",
      "session_id" => "session_x"
    })

    link.(%{"ev" => "turn_done", "id" => "session_x:turn_done:1", "session_id" => "session_x"})
    until(fn -> Client.status(c).outbox == 0 and length(events(ctx, "t_native")) == 8 end)
    # the injected user row (it carries its command id) proves delivery: one input.delivered for the message_status row
    assert [%{"node" => ^sid, "payload" => %{"cmd_id" => "cmd-1", "how" => "injected"}}] =
             Enum.filter(events(ctx, "t_native"), &(&1["type"] == "input.delivered"))

    assert [%{"node" => ^sid, "payload" => %{"cmd_id" => "cmd-1", "new_turn" => true}}] =
             Enum.filter(events(ctx, "t_native"), &(&1["type"] == "turn.started"))

    assert [%{"node" => ^sid, "payload" => %{"outcome" => "done"}}] =
             Enum.filter(events(ctx, "t_native"), &(&1["type"] == "turn.ended"))

    refute Enum.any?(events(ctx, "t_native"), &(&1["type"] == "text_delta"))

    assert_receive {:stream, ^sid, %{"ev" => "text_delta", "text" => "HISTORY: READY-1"}}, 2_000
    assert_receive {:ext_stream, "t_native", %{"node" => ^sid, "ev" => %{"type" => "message_end"}}}, 2_000

    rows = fn ->
      Polianka.EventStore.Reader.entities(ctx.store, "transcript_entry", sid)
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort_by(& &1["ord"])
    end

    until(fn -> length(rows.()) == 4 end)

    assert [
             %{
               "kind" => "user",
               "entry_id" => "u:session_x:user:1",
               "body" => %{"text" => "hello", "cmd_id" => "cmd-1"}
             },
             %{"kind" => "assistant_text", "body" => %{"text" => "HISTORY: READY-1"}},
             %{"kind" => "tool_call", "body" => %{"tool" => %{"name" => "bash", "args" => %{"command" => "ls"}}}},
             %{"kind" => "tool_result", "body" => %{"text" => "a\nb"}}
           ] = rows.()

    # replay of the same events (edge restart re-emits): no duplicates
    Polianka.EdgeLink.Native.project(
      EventStore,
      ctx.store,
      "t_native",
      Enum.map(events(ctx, "t_native"), &update_in(&1, ["payload"], fn p -> Map.put(p, "sid", sid) end))
    )

    assert length(rows.()) == 4

    # a TUI prompt read from history after its reply carries the turn's start time: it lands before the reply
    reply = Enum.find(rows.(), &(&1["kind"] == "assistant_text"))
    early = reply["ts"] |> DateTime.from_iso8601() |> elem(1) |> DateTime.add(-1, :millisecond) |> DateTime.to_iso8601()

    Polianka.EdgeLink.Native.project(EventStore, ctx.store, "t_native", [
      %{
        "id" => "session_x:user:hist:2:abcd",
        "type" => "user",
        "payload" => %{"sid" => sid, "text" => "from tui", "via" => "tui", "actor" => "human", "ts" => early}
      }
    ])

    assert ["user", "user", "assistant_text", "tool_call", "tool_result"] == Enum.map(rows.(), & &1["kind"])
    assert %{"body" => %{"text" => "from tui"}} = Enum.at(rows.(), 1)
    stop(c)
  end
end
