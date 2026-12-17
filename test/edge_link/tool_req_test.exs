defmodule Polianka.EdgeLinkToolReqTest do
  @moduledoc "tool_req / queue_tool failure paths: offline, topic stuck (retry), resend after the core comes back."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.EdgeLink.{Core, Client}
  alias Polianka.EdgeStore
  alias Polianka.Test.ToolHost

  @topic "tp_tr"
  @root "s_root"

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "pe-ltr-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)
    host = ToolHost.boot(dir, edge: nil)
    ToolHost.topic(@topic, @root)
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "edge1"})
    Polianka.Topic.HostAuth.reload()

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      Polianka.Topic.HostAuth.reload()
      File.rm_rf(dir)
    end)

    Map.merge(ctx, %{store: host.store, dir: dir})
  end

  # the topic's server stops answering (a stuck call) until `resume/0`
  defp suspend, do: :sys.suspend(Polianka.Topic.whereis(@topic))
  defp resume, do: :sys.resume(Polianka.Topic.whereis(@topic))
  defp posts, do: Enum.count(ToolHost.types(@topic), &(&1 == "post.created"))

  defp web(ctx, port \\ 0) do
    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: ctx.store)
    plug = {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000, tool_opts: [timeout: 1_000]]}
    {:ok, web} = Bandit.start_link(plug: plug, port: port, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    Map.merge(ctx, %{core: core, port: port, web: web})
  end

  defp client(ctx, port, extra \\ []) do
    name = :"cl_#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      url: "ws://127.0.0.1:#{port}/ws/edge",
      token: "tok1",
      edge: "edge1",
      db: Path.join(ctx.dir, "edge.db"),
      ping_ms: 200,
      dead_ms: 1_000,
      backoff_ms: 50,
      backoff_max_ms: 200
    ]

    {:ok, pid} = Client.start_link(opts ++ extra)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {name, pid}
  end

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

  defp frame(n), do: ToolHost.frame(n, "hub_post", %{"takeaway" => "x#{n}"}, @root, @topic)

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
    assert {:error, :offline} = Client.tool_req(cl, frame(1), 2_000)
    assert {:error, :not_sent} = Client.tool_req_unsent(cl, frame(1), 2_000)
    assert System.monotonic_time(:millisecond) - t0 < 500

    assert :ok = Client.queue_tool(cl, frame(2))
    assert :ok = Client.queue_tool(cl, frame(2))
    assert [%{"req_id" => r2}] = EdgeStore.tool_all(:sys.get_state(pid).db)
    assert r2 == ToolHost.req(2)

    capture_log(fn -> web(ctx, port) end)
    until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) == [] end)
    assert posts() == 1
  end

  test "topic stuck: the reply says retry, the durable frame stays queued and is re-sent until handled", ctx do
    ctx = web(ctx)
    {cl, pid} = client(ctx, ctx.port)
    until(fn -> :sys.get_state(pid).up end)
    suspend()
    on_exit(fn -> if Polianka.Topic.whereis(@topic), do: resume() end)

    capture_log(fn ->
      assert {:ok, %{"retry" => true, "req_id" => id}} = Client.tool_req(cl, frame(3), 3_000)
      assert id == ToolHost.req(3)
      assert :ok = Client.queue_tool(cl, frame(4))
      Polianka.TestWait.until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) != [] end)
    end)

    assert [%{"req_id" => r4}] = EdgeStore.tool_all(:sys.get_state(pid).db)
    assert r4 == ToolHost.req(4)

    resume()
    # resend is periodic (5 s); a reconnect forces it, so drop the link
    {:ok, {_, port}} = ThousandIsland.listener_info(ctx.web)

    capture_log(fn ->
      :ok = Supervisor.stop(ctx.web)
      web(ctx, port)
    end)

    until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) == [] end)
    # both frames filed once, however often they were sent
    assert posts() == 2
  end

  test "a queued write core refuses is reported to the session through :tool_refused, once", ctx do
    ctx = web(ctx)
    me = self()
    {cl, pid} = client(ctx, ctx.port, tool_refused: fn frame, text -> send(me, {:refused, frame, text}) end)
    until(fn -> :sys.get_state(pid).up end)

    bad = ToolHost.frame(7, "hub_ask", %{"takeaway" => String.duplicate("x", 200)}, @root, @topic)

    capture_log(fn ->
      assert :ok = Client.queue_tool(cl, bad)
      assert_receive {:refused, %{"tool" => "hub_ask", "session_id" => @root}, text}, 5_000
      assert text =~ "takeaway"
    end)

    until(fn -> EdgeStore.tool_all(:sys.get_state(pid).db) == [] end)
    refute_receive {:refused, _, _}, 300
  end

  test "timeout: no tool_res within the deadline returns {:error, :timeout} and the waiter is dropped", ctx do
    ctx = web(ctx)
    {cl, pid} = client(ctx, ctx.port)
    until(fn -> :sys.get_state(pid).up end)
    # a topic that does not answer within the client deadline
    suspend()

    capture_log(fn ->
      assert {:error, :timeout} = Client.tool_req(cl, frame(5), 300)
    end)

    resume()
    assert :sys.get_state(pid).tool_waits == %{}
  end

  test "a tool_req is answered while the core is busy committing a batch of events", ctx do
    ctx = web(ctx)
    {cl, pid} = client(ctx, ctx.port)
    until(fn -> :sys.get_state(pid).up end)

    # the writer is stuck (a long commit); a batch is on its way to it
    :sys.suspend(ctx.core)

    try do
      Client.publish(cl, "s1", "t1", %{"id" => "e_busy", "type" => "note", "payload" => %{"text" => "x"}})
      Process.sleep(150)
      t0 = System.monotonic_time(:millisecond)
      assert {:ok, %{"ok" => true}} = Client.tool_req(cl, frame(6), 2_000)
      assert System.monotonic_time(:millisecond) - t0 < 500
    after
      :sys.resume(ctx.core)
    end

    # the batch is committed and acked once the writer is back
    until(fn -> :sys.get_state(pid).acked >= 1 end)
  end
end
