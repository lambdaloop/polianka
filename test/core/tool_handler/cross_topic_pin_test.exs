defmodule Polianka.Core.ToolHandler.CrossTopicPinTest do
  # Pins today's cross-topic reads of the tool handler (a session id or ledger text of another
  # topic is visible to a call); the per-topic executor keeps them through Polianka.Tools.Lookup.
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @ta "tp_pin_a"
  @tb "tp_pin_b"
  @ra "s_root_a"
  @rb "s_root_b"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :edge_core_pin
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    Application.put_env(:polianka, :resume_ack_ms, 300)
    on_exit(fn ->
      Application.delete_env(:polianka, :test_edge_core)
      Application.delete_env(:polianka, :resume_ack_ms)
    end)
    proj = Enum.reduce([{@ta, @ra}, {@tb, @rb}], Polianka.Projection.new(), fn {t, r}, p -> Polianka.Projection.apply(p, hello(t, r)) end)
    # a session of topic A whose parent is the root of topic B (a moved session keeps its parent id)
    moved = %{"id" => "moved_ev", "seq" => 0, "rowid" => 0, "type" => "session.spawned", "topic" => @ta, "ts" => "2024-11-20T00:00:01Z",
              "received_at" => "2024-11-20T00:00:01Z", "payload" => %{"session" => %{"id" => "s_moved", "name" => "moved", "parent" => @rb, "topic" => @ta}}}
    proj = Polianka.Projection.apply(proj, moved)
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @ta, projection: proj)
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    %{h: h}
  end

  defp hello(t, root) do
    at = "2024-11-20T00:00:00Z"
    %{"id" => "hello_" <> t, "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => t, "ts" => at, "received_at" => at,
      "payload" => %{"topic" => %{"id" => t, "name" => t, "root_session" => root, "host" => "h", "settings" => %{}}}}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp call(h, n, topic, tool, args, from) do
    ToolHandler.handle(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "edge" => "ws1", "topic" => topic}, server: h)
  end

  test "hub_send reaches a session of another topic by id", %{h: h} do
    assert call(h, 1, @tb, "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(1))
    r = call(h, 2, @ta, "hub_send", %{"to" => kid, "text" => "hi"}, @ra)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid}}}
  end

  test "ledger_append sees active entries of other topics (duplicate check is global)", %{h: h} do
    text = "the build uses the shared cache directory for artifacts"
    a = call(h, 3, @ta, "ledger_append", %{"type" => "decision", "text" => text}, @ra)
    assert a["ok"], inspect(a)
    b = call(h, 4, @tb, "ledger_append", %{"type" => "decision", "text" => text}, @rb)
    assert b["ok"], inspect(b)
    refute (b["text"] || "") == (a["text"] || ""), "duplicate of another topic's entry should differ from a fresh append"
  end

  test "hub_kill by a topic's root stops a session of another topic", %{h: h} do
    assert call(h, 5, @tb, "hub_spawn", %{"task" => "x", "name" => "kid2"}, @rb)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(5))
    r = call(h, 6, @ta, "hub_kill", %{"id" => kid}, @ra)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "kill", "session" => ^kid}}}
  end

  test "contact_parent reaches a parent that lives in another topic", %{h: h} do
    r = call(h, 8, @ta, "contact_parent", %{"message" => "hello", "reason" => "message"}, "s_moved")
    assert r["ok"], inspect(r)
    assert r["details"]["to"] == @rb
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => @rb}}}
  end
end
