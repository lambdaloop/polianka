defmodule Polianka.Core.ToolHandler.PerTopicTest do
  # Agent tool calls with flag :tools_per_topic on run inside the topic's Topic.Server. Same scenarios as
  # cross_topic_pin_test.exs (they must read across topics), plus the reply cache and the routing.
  use ExUnit.Case, async: false
  alias Polianka.Core.{Indexes, ToolHandler}
  alias Polianka.Core.ToolHandler.Dispatch
  alias Polianka.EdgeLink.Core
  alias Polianka.{EventStore, Topic}

  @moduletag :tmp_dir
  @store :per_topic_test_store
  @ra "s_root_a"
  @rb "s_root_b"

  defp ta, do: :persistent_term.get({__MODULE__, :ta})
  defp tb, do: :persistent_term.get({__MODULE__, :tb})

  setup %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    :persistent_term.put({__MODULE__, :ta}, "tp_a#{n}")
    :persistent_term.put({__MODULE__, :tb}, "tp_b#{n}")
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(Indexes), do: start_supervised!(Indexes)
    opts = [path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts})

    prev = Application.get_env(:polianka, Polianka.Topic)
    topic_cfg = [store: EventStore, store_name: @store, projection: Polianka.Projection, blobs: Polianka.Blobs]
    Application.put_env(:polianka, Polianka.Topic, topic_cfg)
    core = :edge_core_per_topic
    {:ok, _} = Core.start_link(name: core, store: @store)
    Application.put_env(:polianka, :test_edge_core, core)
    Application.put_env(:polianka, :resume_ack_ms, 300)
    :persistent_term.put({Polianka.Flags, :tools_per_topic}, %{default: true, topics: MapSet.new()})

    on_exit(fn ->
      :persistent_term.erase({Polianka.Flags, :tools_per_topic})
      Application.delete_env(:polianka, :test_edge_core)
      Application.delete_env(:polianka, :resume_ack_ms)
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    for {t, r} <- [{ta(), @ra}, {tb(), @rb}] do
      {:ok, _} = Topic.ensure_started(t)
      {:ok, _} = Topic.append(t, [%{"type" => "topic.hello", "payload" => %{"topic" => %{"id" => t, "name" => t, "root_session" => r, "host" => "h", "settings" => %{}}}}])
    end

    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    :ok
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp call(n, topic, tool, args, from) do
    ToolHandler.handle(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "topic" => topic}, edge: "ws1")
  end

  test "hub_spawn runs in the topic and indexes the new session" do
    r = call(1, tb(), "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(1))
    assert Indexes.session_topic(kid) == tb()
    tpc = tb()
    assert {:ok, %{"topic" => ^tpc}} = Topic.row(tb(), "sessions", kid)
    # the topic server (not the global handler) wrote it
    assert {:ok, evs} = EventStore.read(@store, tb(), 0, 100)
    assert Enum.any?(evs, &(&1["type"] == "session.spawned"))
  end

  test "a retried call returns the first reply without running again" do
    r1 = call(2, ta(), "hub_spawn", %{"task" => "x", "name" => "once"}, @ra)
    assert r1["ok"]
    {:ok, before} = Topic.info(ta())
    assert call(2, ta(), "hub_spawn", %{"task" => "x", "name" => "once"}, @ra) == r1
    assert {:ok, ^before} = Topic.info(ta())
  end

  test "hub_send reaches a session of another topic through the index" do
    assert call(3, tb(), "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(3))
    r = call(4, ta(), "hub_send", %{"to" => kid, "text" => "hi"}, @ra)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid}}}
  end

  test "ledger_append finds a duplicate recorded in another topic" do
    text = "The deployment pipeline must run the migration check before every release."
    r = call(5, ta(), "ledger_append", %{"type" => "fact", "text" => text}, @ra)
    assert r["ok"], inspect(r)
    r2 = call(6, tb(), "ledger_append", %{"type" => "fact", "text" => text}, @rb)
    assert r2["ok"], inspect(r2)
    assert r2["details"]["duplicate"] == true
  end

  test "the shadow build on the topic's table-backed projection equals the reply (Dispatch smoke)" do
    Application.put_env(:polianka, :tools_shadow, true)
    on_exit(fn -> Application.delete_env(:polianka, :tools_shadow) end)
    Polianka.Counters.ensure()
    Polianka.Counters.reset()
    assert call(9, ta(), "hub_spawn", %{"task" => "x", "name" => "kid"}, @ra)["ok"]
    frame = %{"t" => "tool_req", "req_id" => req(10), "tool" => "hub_list", "args" => %{"scope" => "all"}, "session_id" => @ra, "cwd" => "/w", "topic" => ta()}
    reply = ToolHandler.handle(frame, edge: "ws1")
    assert reply["ok"], inspect(reply)
    assert Dispatch.route(frame, []) == {:topic, ta()}

    # the same tool built on Topic.projection_state (the Store handle) gives the same text and details
    assert :ok = Dispatch.shadow(frame, [], reply)
    # a tampered reply is counted, so the shadow did run and compare
    assert :ok = Dispatch.shadow(frame, [], Map.put(reply, "text", "other"))
    Polianka.TestWait.until(fn -> Polianka.Counters.count(:tools_shadow_mismatch) >= 1 end, 5_000)
    Process.sleep(200)
    assert Polianka.Counters.count(:tools_shadow_mismatch) == 1
  end

  test "hub_kill by a topic's root stops a session of another topic" do
    assert call(7, tb(), "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(7))
    r = call(8, ta(), "hub_kill", %{"id" => kid}, @ra)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "kill", "session" => ^kid}}}
  end

end
