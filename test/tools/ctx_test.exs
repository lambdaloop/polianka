defmodule Polianka.Tools.CtxTest do
  use ExUnit.Case, async: false
  alias Polianka.Tools.Ctx
  alias Polianka.Core.ToolHandler
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.EdgeLink.{Core, Client}
  alias Polianka.Topic.HostAuth

  @moduletag :tmp_dir
  @topic "tp_ctx"
  @root "s_root"

  defp seeded do
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "ctx", "root_session" => @root, "host" => "h", "settings" => %{}}}}
    Polianka.Projection.apply(Polianka.Projection.new(), hello)
  end

  defp core_node(dir) do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: :off, disk_ms: :off, backup_hour: :off, lock_wait: 2_000)
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: seeded())
    {store, h}
  end

  defp types(store), do: Reader.read(store, @topic, 0, 100) |> elem(1) |> Enum.map(& &1["type"])

  defp until(f, ms \\ 10_000) do
    cond do
      f.() -> :ok
      ms <= 0 -> flunk("condition not met")
      true -> Process.sleep(20); until(f, ms - 20)
    end
  end

  test "res_data converts tool_res frames" do
    assert Ctx.res_data(%{"ok" => true, "text" => "hi"}) == {:ok, "hi"}
    assert Ctx.res_data(%{"ok" => true, "text" => "hi", "details" => %{"a" => 1}}) == {:ok, %{"a" => 1, "text" => "hi"}}
    assert Ctx.res_data(%{"ok" => false, "text" => "bad"}) == {:error, "bad"}
  end

  test "no client, no handler: tools error instead of crashing" do
    ctx = Ctx.build("s1", "t1", "/w", nil, client: :nope_client, handler: :nope_handler)
    assert {:error, _} = Polianka.Tools.call(ctx, "hub_post", %{"takeaway" => "x"})
  end

  test "core-only: hub_post via a local ToolHandler lands post.created", %{tmp_dir: dir} do
    {store, h} = core_node(dir)
    ctx = Ctx.build(@root, @topic, "/w", nil, client: :nope_client, handler: h)
    assert {:ok, _} = Polianka.Tools.call(ctx, "hub_post", %{"takeaway" => "local finding"})
    until(fn -> "post.created" in types(store) end)
  end

  test "integration: hub_post over the edge-link loopback lands post.created once", %{tmp_dir: dir} do
    Polianka.Config.put_test(:ext_hosts, %{"tokc" => "edgec"})
    HostAuth.reload()
    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      HostAuth.reload()
    end)
    {store, h} = core_node(dir)
    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    {:ok, web} = Bandit.start_link(plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000, tool_opts: [tool_handler: h]]},
                                   port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    cl = :"cl_#{System.unique_integer([:positive])}"
    {:ok, pid} = Client.start_link(name: cl, url: "ws://127.0.0.1:#{port}/ws/edge", token: "tokc", edge: "edgec",
                                   db: Path.join(dir, "edge.db"), ping_ms: 200, dead_ms: 1_000, backoff_ms: 50, backoff_max_ms: 300)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    ctx = Ctx.build(@root, @topic, "/w", nil, client: cl, handler: :nope_handler)
    assert {:ok, %{"details" => %{"queued" => true}}} = Polianka.Tools.call(ctx, "hub_post", %{"takeaway" => "edge finding"})
    until(fn -> "post.created" in types(store) end)
    # sync round trip (read tool) through tool_req
    assert {:ok, %{"text" => t}} = Polianka.Tools.call(ctx, "hub_watches", %{})
    assert is_binary(t)
    # outbox drained after ack, and the post was filed once
    until(fn -> Polianka.EdgeStore.tool_all(:sys.get_state(cl).db) == [] end)
    assert Enum.count(types(store), &(&1 == "post.created")) == 1
  end
end
