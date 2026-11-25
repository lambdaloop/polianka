defmodule Polianka.EdgeLinkToolReqTest do
  @moduledoc "tool_req / queue_tool failure paths: offline, handler down (retry), resend after the core comes back."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.{EventStore, EdgeStore}
  alias Polianka.EdgeLink.{Core, Client}

  defmodule FakeHandler do
    @moduledoc "Stands in for Core.ToolHandler: answers every frame ok and records req_ids."
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, [], name: name)
    def seen(name), do: GenServer.call(name, :seen)
    def init(_), do: {:ok, []}
    def handle_call(:seen, _, st), do: {:reply, Enum.reverse(st), st}
    def handle_call({:handle, %{"req_id" => id}, _topic}, _, st),
      do: {:reply, %{"t" => "tool_res", "req_id" => id, "ok" => true, "data" => %{"n" => length(st) + 1}}, [id | st]}
    def handle_call({:handle, frame, topic, _sent_ms}, from, st), do: handle_call({:handle, frame, topic}, from, st)
  end

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "pe-ltr-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: :off, disk_ms: :off, backup_hour: :off, lock_wait: 2_000)
    Application.put_env(:polianka, :ext_hosts, %{"tok1" => "edge1"})
    Polianka.Topic.HostAuth.reload()
    on_exit(fn ->
      Application.delete_env(:polianka, :ext_hosts)
      Polianka.Topic.HostAuth.reload()
      File.rm_rf(dir)
    end)
    Map.merge(ctx, %{store: store, dir: dir, handler: :"th_#{System.unique_integer([:positive])}"})
  end

  defp web(ctx, port \\ 0) do
    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: ctx.store)
    plug = {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000, tool_opts: [tool_handler: ctx.handler, timeout: 1_000]]}
    {:ok, web} = Bandit.start_link(plug: plug, port: port, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    Map.merge(ctx, %{core: core, port: port, web: web})
  end

  defp client(ctx, port) do
    name = :"cl_#{System.unique_integer([:positive])}"
    opts = [name: name, url: "ws://127.0.0.1:#{port}/ws/edge", token: "tok1", edge: "edge1", db: Path.join(ctx.dir, "edge.db"),
            ping_ms: 200, dead_ms: 1_000, backoff_ms: 50, backoff_max_ms: 200]
    {:ok, pid} = Client.start_link(opts)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {name, pid}
  end

  defp until(f, ms \\ 10_000) do
    cond do
      f.() -> :ok
      ms <= 0 -> flunk("condition not met")
      true -> Process.sleep(20); until(f, ms - 20)
    end
  end

  defp frame(id), do: %{"t" => "tool_req", "req_id" => id, "tool" => "hub_post", "args" => %{"text" => "x"}, "session_id" => "s1"}

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, p} = :inet.port(s)
    :gen_tcp.close(s)
    p
  end

  test "offline: tool_req fails fast, queue_tool persists and is delivered once the core comes up", ctx do
    port = free_port()
    {cl, pid} = client(ctx, port)
    t0 = System.monotonic_time(:millisecond)
    assert {:error, :offline} = Client.tool_req(cl, frame("r-off"), 2_000)
    assert System.monotonic_time(:millisecond) - t0 < 500

    assert :ok = Client.queue_tool(cl, frame("r-q1"))
    assert :ok = Client.queue_tool(cl, frame("r-q1"))
    assert [%{"req_id" => "r-q1"}] = EdgeStore.tool_all(:sys.get_state(pid).db)

    {:ok, _} = FakeHandler.start_link(ctx.handler)
    capture_log(fn -> web(ctx, port) end)
    until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) == [] end)
    assert FakeHandler.seen(ctx.handler) == ["r-q1"]
  end

  test "handler down: the reply says retry, the durable frame stays queued and is re-sent until handled", ctx do
    ctx = web(ctx)
    {cl, pid} = client(ctx, ctx.port)
    until(fn -> :sys.get_state(pid).up end)

    capture_log(fn ->
      assert {:ok, %{"retry" => true, "req_id" => "r-s"}} = Client.tool_req(cl, frame("r-s"), 3_000)
      assert :ok = Client.queue_tool(cl, frame("r-d"))
      Polianka.TestWait.until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) != [] end)
    end)
    assert [%{"req_id" => "r-d"}] = EdgeStore.tool_all(:sys.get_state(pid).db)

    {:ok, _} = FakeHandler.start_link(ctx.handler)
    # resend is periodic (5 s); a reconnect forces it, so drop the link
    {:ok, {_, port}} = ThousandIsland.listener_info(ctx.web)
    capture_log(fn ->
      :ok = Supervisor.stop(ctx.web)
      web(ctx, port)
    end)
    until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) == [] end)
    assert "r-d" in FakeHandler.seen(ctx.handler)
  end

  test "timeout: no tool_res within the deadline returns {:error, :timeout} and the waiter is dropped", ctx do
    slow = ctx.handler
    # a handler that never answers within the client deadline
    spawn_link(fn ->
      Process.register(self(), slow)
      receive do: (:never -> :ok)
    end)
    ctx = web(ctx)
    {cl, pid} = client(ctx, ctx.port)
    until(fn -> :sys.get_state(pid).up end)
    capture_log(fn ->
      assert {:error, :timeout} = Client.tool_req(cl, frame("r-t"), 300)
    end)
    assert :sys.get_state(pid).tool_waits == %{}
  end
  test "a tool_req is answered while the core is busy committing a batch of events", ctx do
    {:ok, _} = FakeHandler.start_link(ctx.handler)
    ctx = web(ctx)
    {cl, pid} = client(ctx, ctx.port)
    until(fn -> :sys.get_state(pid).up end)

    # the writer is stuck (a long commit); a batch is on its way to it
    :sys.suspend(ctx.core)

    try do
      Client.publish(cl, "s1", "t1", %{"id" => "e_busy", "type" => "note", "payload" => %{"text" => "x"}})
      Process.sleep(150)
      t0 = System.monotonic_time(:millisecond)
      assert {:ok, %{"ok" => true}} = Client.tool_req(cl, frame("r-busy"), 2_000)
      assert System.monotonic_time(:millisecond) - t0 < 500
    after
      :sys.resume(ctx.core)
    end

    # the batch is committed and acked once the writer is back
    until(fn -> :sys.get_state(pid).acked >= 1 end)
  end
end
