defmodule Polianka.Tools.Hub.TopicNodeCommandsTest do
  # A topic node (role "topic") has no edge link: hub_spawn and hub_send used to fail with
  # "host nonode@nohost is offline since unknown (edge link unavailable)" or were recorded only.
  # There they go straight to the node's own Edge.Runtime (stubbed by :test_node_apply).
  # global app env (:roles, :test_node_apply): not async
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_node_cmds"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir, edge: nil)
    # no edge link at all, as on a topic node
    Application.delete_env(:polianka, :test_edge_core)
    ToolHost.topic(@topic, @root, name: "node")
    me = self()
    Application.put_env(:polianka, :roles, ["topic"])
    Application.put_env(:polianka, :test_node_apply, fn cmd -> reply(me, cmd) end)

    on_exit(fn ->
      Application.delete_env(:polianka, :roles)
      Application.delete_env(:polianka, :test_node_apply)
    end)

    :ok
  end

  defp reply(me, cmd) do
    send(me, {:applied, cmd})

    case Process.get(:refuse) || :persistent_term.get({__MODULE__, :refuse}, nil) do
      nil -> %{"accepted" => true}
      e -> %{"accepted" => false, "error" => e}
    end
  end

  defp call(n, tool, args, from), do: ToolHost.call(@topic, n, tool, args, from, %{"edge" => "nonode@nohost"})

  test "hub_spawn and hub_send on a topic node apply on the node's own runtime" do
    r = call(1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)
    assert r["ok"], inspect(r)
    refute r["text"] =~ "offline"
    refute r["text"] =~ " on "
    assert r["text"] =~ ~r/^Spawned kid \(s_[a-z0-9]+\)\.$/
    kid = "s_" <> String.downcase(ToolHost.req(1))
    assert_receive {:applied, %{"op" => "spawn", "session" => ^kid, "topic" => @topic}}

    spawned = Enum.find(ToolHost.events(@topic), &(&1["type"] == "session.spawned"))
    refute Map.has_key?(spawned["payload"], "host")
    assert spawned["payload"]["session"]["status"] == "starting"

    r = call(2, "hub_send", %{"to" => "kid", "text" => "please rebase"}, @root)
    assert r["ok"], inspect(r)
    assert_receive {:applied, %{"op" => "rpc", "session" => ^kid, "rpc" => %{"message" => m}}}
    assert m =~ "please rebase"
  end

  test "a command the node's runtime refuses is a hub_spawn error, not a silent record" do
    :persistent_term.put({__MODULE__, :refuse}, "no room")
    on_exit(fn -> :persistent_term.erase({__MODULE__, :refuse}) end)

    r = call(1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)
    refute r["ok"]
    assert r["text"] =~ "this topic node"
    assert r["text"] =~ "no room"
    assert_receive {:applied, %{"op" => "spawn"}}
  end

  test "broker events on a topic node land in the topic's own store" do
    # no link client: Sink.edge_publish once dropped them, so approvals never showed up
    Polianka.Broker.Glue.publish(@root, @topic, "grant.changed", %{"op" => "revoked", "grant" => "g1"})
    Polianka.TestWait.until(fn -> "grant.changed" in ToolHost.types(@topic) end)
  end
end
