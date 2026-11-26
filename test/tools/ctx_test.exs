defmodule Polianka.Tools.CtxTest do
  use ExUnit.Case, async: false
  alias Polianka.Tools.Ctx
  alias Polianka.EdgeLink.Client
  alias Polianka.EventStore.Reader
  alias Polianka.Test.ToolHost
  alias Polianka.Topic.HostAuth

  @moduletag :tmp_dir
  @topic "tp_ctx"
  @root "s_root"

  defp core_node(dir) do
    host = ToolHost.boot(dir, edge: nil)
    ToolHost.topic(@topic, @root, name: "ctx")
    {host.store, host.core}
  end

  defp types(store), do: Reader.read(store, @topic, 0, 100) |> elem(1) |> Enum.map(& &1["type"])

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

  test "res_data converts tool_res frames" do
    assert Ctx.res_data(%{"ok" => true, "text" => "hi"}) == {:ok, "hi"}
    assert Ctx.res_data(%{"ok" => true, "text" => "hi", "details" => %{"a" => 1}}) == {:ok, %{"a" => 1, "text" => "hi"}}
    assert Ctx.res_data(%{"ok" => false, "text" => "bad"}) == {:error, "bad"}
  end

  test "no client, no topic: tools error instead of crashing" do
    ctx = Ctx.build("s1", "t1", "/w", nil, client: :nope_client)
    assert {:error, _} = Polianka.Tools.call(ctx, "hub_post", %{"takeaway" => "x"})
  end

  test "core-only: hub_post through the local topic server lands post.created", %{tmp_dir: dir} do
    {store, _core} = core_node(dir)
    ctx = Ctx.build(@root, @topic, "/w", nil, client: :nope_client)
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

    {store, core} = core_node(dir)
    plug = {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000, tool_opts: [timeout: 5_000]]}
    {:ok, web} = Bandit.start_link(plug: plug, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    cl = :"cl_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Client.start_link(
        name: cl,
        url: "ws://127.0.0.1:#{port}/ws/edge",
        token: "tokc",
        edge: "edgec",
        db: Path.join(dir, "edge.db"),
        ping_ms: 200,
        dead_ms: 1_000,
        backoff_ms: 50,
        backoff_max_ms: 300
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    ctx = Ctx.build(@root, @topic, "/w", nil, client: cl)

    assert {:ok, %{"details" => %{"queued" => true}}} =
             Polianka.Tools.call(ctx, "hub_post", %{"takeaway" => "edge finding"})

    until(fn -> "post.created" in types(store) end)
    # sync round trip (read tool) through tool_req
    assert {:ok, %{"text" => t}} = Polianka.Tools.call(ctx, "hub_watches", %{})
    assert is_binary(t)
    # outbox drained after ack, and the post was filed once
    until(fn -> Polianka.EdgeStore.tool_all(:sys.get_state(cl).db) == [] end)
    assert Enum.count(types(store), &(&1 == "post.created")) == 1
  end
end
