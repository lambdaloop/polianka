defmodule Polianka.Tools.Hub.CrossTopicTest do
  # Agent tool calls run inside the topic's Topic.Server (Polianka.Tools.Dispatch). A call still sees other
  # topics: a session id or ledger text of another topic is visible through Polianka.Tools.Hub.Lookup.
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Core.Indexes
  alias Polianka.Test.ToolHost
  alias Polianka.Topic

  @moduletag :tmp_dir
  @ta "tp_x_a"
  @tb "tp_x_b"
  @ra "s_root_a"
  @rb "s_root_b"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    ToolHost.topic(@ta, @ra)
    ToolHost.topic(@tb, @rb)
    :ok
  end

  defp req(n), do: ToolHost.req(n)
  defp call(n, topic, tool, args, from), do: ToolHost.call(topic, n, tool, args, from)

  test "hub_spawn runs in the topic and indexes the new session" do
    r = call(1, @tb, "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(1))
    assert Indexes.session_topic(kid) == @tb
    assert {:ok, %{"topic" => @tb}} = Topic.row(@tb, "sessions", kid)
    assert "session.spawned" in ToolHost.types(@tb)
  end

  test "a retried call returns the first reply without running again" do
    r1 = call(2, @ta, "hub_spawn", %{"task" => "x", "name" => "once"}, @ra)
    assert r1["ok"]
    {:ok, before} = Topic.info(@ta)
    assert call(2, @ta, "hub_spawn", %{"task" => "x", "name" => "once"}, @ra) == r1
    assert {:ok, ^before} = Topic.info(@ta)
  end

  test "B117: ledger_supersede refuses an entry of another topic instead of recording a no-op" do
    text = "The nightly export must finish before the report job starts every day."
    r = call(7, @ta, "ledger_append", %{"type" => "fact", "text" => text}, @ra)
    assert r["ok"], inspect(r)
    id = r["details"]["id"]
    r2 = call(8, @tb, "ledger_supersede", %{"id" => id, "entry" => %{"text" => "x"}, "reason" => "r"}, @rb)
    refute r2["ok"]
    assert inspect(r2) =~ "another topic"

    assert call(
             9,
             @ta,
             "ledger_supersede",
             %{"id" => id, "entry" => %{"text" => "The export runs at night."}, "reason" => "r"},
             @ra
           )["ok"]
  end

  test "hub_send reaches a session of another topic through the index" do
    assert call(3, @tb, "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(3))
    r = call(4, @ta, "hub_send", %{"to" => kid, "text" => "hi"}, @ra)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid}}}
  end

  test "ledger_append finds a duplicate recorded in another topic" do
    text = "The deployment pipeline must run the migration check before every release."
    r = call(5, @ta, "ledger_append", %{"type" => "fact", "text" => text}, @ra)
    assert r["ok"], inspect(r)
    r2 = call(6, @tb, "ledger_append", %{"type" => "fact", "text" => text}, @rb)
    assert r2["ok"], inspect(r2)
    assert r2["details"]["duplicate"] == true
  end

  test "hub_kill and hub_session by a topic's root refuse a session of another topic" do
    assert call(7, @tb, "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(req(7))
    r = call(8, @ta, "hub_kill", %{"id" => kid}, @ra)
    refute r["ok"], inspect(r)
    assert inspect(r) =~ "unknown_target"
    refute_receive {:pushed, %{"cmd" => %{"op" => "kill"}}}, 100
    r2 = call(9, @ta, "hub_session", %{"op" => "archive", "id" => kid}, @ra)
    refute r2["ok"], inspect(r2)
    assert inspect(r2) =~ "unknown_target"
    # its own root still stops it
    r3 = call(10, @tb, "hub_kill", %{"id" => kid}, @rb)
    assert r3["ok"], inspect(r3)
  end

  test "hub_approve refuses an ask of another topic" do
    r = call(11, @tb, "hub_ask", %{"takeaway" => "ship it?", "options" => ["yes", "no"], "recommended" => "yes"}, @rb)
    assert r["ok"], inspect(r)
    ask = r["details"]["ask"] || r["details"]["id"]
    assert is_binary(ask), inspect(r)
    r2 = call(12, @ta, "hub_approve", %{"ask" => ask, "option" => "no"}, @ra)
    refute r2["ok"], inspect(r2)
    assert inspect(r2) =~ "unknown ask"
  end

  test "contact_parent reaches a parent that lives in another topic" do
    # a session of topic A whose parent is the root of topic B (a moved session keeps its parent id)
    moved = %{
      "id" => "moved_ev",
      "type" => "session.spawned",
      "ts" => "2024-11-20T00:00:01Z",
      "node" => "s_moved",
      "payload" => %{"session" => %{"id" => "s_moved", "name" => "moved", "parent" => @rb, "topic" => @ta}}
    }

    {:ok, _} = Topic.append(@ta, [moved])
    r = call(9, @ta, "contact_parent", %{"message" => "hello", "reason" => "message"}, "s_moved")
    assert r["ok"], inspect(r)
    assert r["details"]["to"] == @rb
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => @rb}}}
  end

  test "the boot rebuild restores the session index from the store" do
    assert call(10, @tb, "hub_spawn", %{"task" => "x", "name" => "kid"}, @rb)["ok"]
    kid = "s_" <> String.downcase(req(10))
    assert Indexes.session_topic(kid) == @tb
    :ets.delete_all_objects(:polianka_session_index)
    :ets.delete_all_objects(:polianka_id_index)
    assert Indexes.session_topic(kid) == nil
    assert is_integer(Indexes.rebuild(ToolHost.store()))
    assert Indexes.session_topic(kid) == @tb
  end

  test "Indexes turns ready when its boot rebuild reports back" do
    :ets.delete(:polianka_session_index, :ready)
    refute Indexes.ready?()
    send(Process.whereis(Indexes), {:rebuilt, 0})
    _ = :sys.get_state(Indexes)
    assert Indexes.ready?()
  end

  test "two topics reading each other's sessions at once do not deadlock" do
    assert call(11, @ta, "hub_spawn", %{"task" => "x", "name" => "ka"}, @ra)["ok"]
    assert call(12, @tb, "hub_spawn", %{"task" => "x", "name" => "kb"}, @rb)["ok"]
    ka = "s_" <> String.downcase(req(11))
    kb = "s_" <> String.downcase(req(12))

    tasks =
      for n <- 0..9 do
        {topic, root, to} = if rem(n, 2) == 0, do: {@ta, @ra, kb}, else: {@tb, @rb, ka}
        Task.async(fn -> call(100 + n, topic, "hub_send", %{"to" => to, "text" => "ping #{n}"}, root) end)
      end

    for r <- Task.await_many(tasks, 15_000), do: assert(r["ok"], inspect(r))
  end
end
