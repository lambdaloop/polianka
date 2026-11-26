defmodule Polianka.Core.ToolHandler.StartCardTest do
  @moduledoc "G21/G22/G23/G31/C41/C52: hub_spawn start cards, routine bounds, proposals, start failure."
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.Core.ToolHandler.{Starts, Tools}
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore
  alias Polianka.Projection

  @moduletag :tmp_dir
  @topic "tp_start"
  @root "s_root"
  @at "2024-11-20T00:00:00Z"

  setup %{tmp_dir: dir} = tags do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    hello = mk("hello", 0, "topic.hello", %{"topic" => %{"id" => @topic, "name" => "t", "root_session" => @root, "host" => "h", "folder" => "/w", "settings" => tags[:settings] || %{}}})
    proj = Enum.reduce([hello | tags[:seed] || []], Projection.new(), &Projection.apply(&2, &1))
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: proj)
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    %{h: h}
  end

  defp mk(id, n, type, p), do: %{"id" => id, "seq" => n, "rowid" => n, "type" => type, "topic" => @topic, "ts" => @at, "received_at" => @at, "payload" => p}

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp spawn_call(h, n, args, extra \\ %{}) do
    frame = Map.merge(%{"t" => "tool_req", "req_id" => req(n), "tool" => "hub_spawn", "args" => args, "session_id" => @root, "cwd" => "/w", "edge" => "ws1"}, extra)
    ToolHandler.handle(frame, server: h)
  end

  # wait on the handler's projection (its own events come back through the store subscription)
  defp await(h, f, tries \\ 200) do
    p = ToolHandler.projection(h)
    cond do
      f.(p) -> p
      tries == 0 -> flunk("state never reached")
      true -> Process.sleep(5); await(h, f, tries - 1)
    end
  end

  defp prop(p, name), do: Enum.find(Projection.rows(p, "proposals"), &(&1["name"] == name))
  defp ask(p, id), do: Enum.find(Projection.rows(p, "asks"), &(&1["id"] == id))

  test "G21: a widening start waits on a Start/Edit/Cancel card and launches nothing", %{h: h} do
    r = spawn_call(h, 1, %{"task" => "edit src", "name" => "w", "access" => %{"write" => ["src/**"]}})
    assert r["ok"], inspect(r)
    assert r["details"]["access_pending"] == true
    assert r["text"] =~ "Start / Edit / Cancel"
    refute_received {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    p = await(h, &(prop(&1, "w") != nil))
    row = prop(p, "w")
    assert row["state"] == "open"
    a = await(h, &(ask(&1, row["ask"]) != nil)) |> ask(row["ask"])
    assert a["access"]["op"] == "start" and a["access"]["proposal"] == row["id"]
    assert Enum.map(a["options"], & &1["id"]) == ~w(start edit cancel)
  end

  test "G22: a routine start (template access) launches without a card", %{h: h} do
    r = spawn_call(h, 2, %{"task" => "read", "name" => "r"})
    assert r["details"]["launch"] == true
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
  end

  @tag settings: %{"auto_approve_starts" => false}
  test "G22: auto_approve_starts false sends even routine starts to the card", %{h: h} do
    r = spawn_call(h, 3, %{"task" => "read", "name" => "r"})
    assert r["details"]["access_pending"] == true
    refute_received {:pushed, _}
  end

  @tag seed: [%{"id" => "sp", "seq" => 1, "rowid" => 1, "type" => "session.spawned", "topic" => "tp_start", "ts" => "2024-11-20T00:00:00Z", "received_at" => "2024-11-20T00:00:00Z",
                "payload" => %{"session" => %{"id" => "s_kid", "name" => "kid", "parent" => "s_root", "mode" => "build", "status" => "idle",
                                              "access" => %{"write" => ["/data/x/**", "dev/specs/**"], "network" => "on", "commit" => true}}}}]
  test "G23: access within the parent's starts at once", %{h: h} do
    r = spawn_call(h, 4, %{"task" => "edit data", "name" => "g", "access" => %{"write" => ["/data/x/y"]}}, %{"session_id" => "s_kid", "actor" => "human"})
    assert r["details"]["launch"] == true, inspect(r)
    r = spawn_call(h, 5, %{"task" => "edit other", "name" => "g2", "access" => %{"write" => ["/data/z/**"]}}, %{"session_id" => "s_kid", "actor" => "human"})
    assert r["details"]["access_pending"] == true, inspect(r)
  end

  test "G31/C52: respawn revises; an agent cannot start; Lili's card Start launches and resolves", %{h: h} do
    assert spawn_call(h, 6, %{"task" => "v1", "name" => "w", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})["ok"]
    p = await(h, &(prop(&1, "w") != nil))
    first = prop(p, "w")["ask"]
    r = spawn_call(h, 7, %{"task" => "v2", "name" => "w", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})
    assert r["text"] =~ "Revised" and r["details"]["version"] == 2
    p = await(h, &(prop(&1, "w")["version"] == 2))
    row = prop(p, "w")
    assert row["body"]["task_md"] == "v2" and row["ask"] != first
    assert await(h, &(ask(&1, first)["status"] == "cancelled")) |> ask(first) |> Map.get("status") == "cancelled"
    r = spawn_call(h, 8, %{"name" => "w", "start" => true})
    assert r["ok"] == false or r["error"], inspect(r)
    assert inspect(r) =~ "only Lili starts"
    card = await(h, &(ask(&1, row["ask"]) != nil)) |> ask(row["ask"])
    assert {:ok, evs, out} = Tools.answer_start_card(p, @topic, card, "start", "2024-11-20T00:01:00Z")
    assert out["details"]["launch"] == true
    types = Enum.map(evs, & &1["type"])
    assert "session.spawned" in types
    res = Enum.find(evs, &(&1["type"] == "session.proposal_resolved"))
    assert res["payload"]["outcome"] == "started" and res["payload"]["proposal"] == row["id"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
  end

  test "start card: v1 -> v2 (access only) -> Start launches with the task as first turn", %{h: h} do
    assert spawn_call(h, 30, %{"task" => "redesign the composer", "name" => "cr", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})["ok"]
    await(h, &(prop(&1, "cr") != nil))
    r = spawn_call(h, 31, %{"name" => "cr", "access" => %{"write" => ["src/**", "lib/**"]}, "host" => "ws1"})
    assert r["details"]["version"] == 2, inspect(r)
    p = await(h, &(prop(&1, "cr")["version"] == 2 and ask(&1, prop(&1, "cr")["ask"]) != nil))
    row = prop(p, "cr")
    assert row["body"]["task_md"] == "redesign the composer"
    {:ok, evs, _} = Tools.answer_start_card(p, @topic, ask(p, row["ask"]), "start", "2024-11-20T00:01:00Z")
    sp = Enum.find(evs, &(&1["type"] == "session.spawned"))["payload"]
    assert sp["spawn"]["task"] == "redesign the composer"
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn", "spawn" => %{"task" => "redesign the composer"}}}}
    # the edge sends the task card as the first message exactly when the spawn carries a task
    assert Polianka.Edge.Runtime.kickoff?(%{"spawn" => sp["spawn"]})
  end

  test "revision: task_edits patch the waiting task instead of resending it", %{h: h} do
    assert spawn_call(h, 40, %{"task" => "redesign the composer bar", "name" => "te", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})["ok"]
    await(h, &(prop(&1, "te") != nil))
    r = spawn_call(h, 41, %{"name" => "te", "task_edits" => [%{"old" => "composer", "new" => "status"}], "host" => "ws1"})
    assert r["details"]["version"] == 2, inspect(r)
    p = await(h, &(prop(&1, "te")["version"] == 2))
    assert prop(p, "te")["body"]["task_md"] == "redesign the status bar"
    bad = spawn_call(h, 42, %{"name" => "te", "task_edits" => [%{"old" => "nope", "new" => "x"}], "host" => "ws1"})
    refute bad["ok"]
  end

  test "revision with only task_edits keeps the previous access (writes and commit)", %{h: h} do
    acc = %{"write" => ["src/**", "lib/**"], "commit" => true}
    assert spawn_call(h, 43, %{"task" => "build the card", "name" => "ka", "access" => acc, "host" => "ws1"})["ok"]
    p1 = await(h, &(prop(&1, "ka") != nil))
    a1 = prop(p1, "ka")["body"]["access"]
    r = spawn_call(h, 44, %{"name" => "ka", "task_edits" => [%{"old" => "card", "new" => "card well"}], "host" => "ws1"})
    assert r["details"]["version"] == 2, inspect(r)
    p = await(h, &(prop(&1, "ka")["version"] == 2 and ask(&1, prop(&1, "ka")["ask"]) != nil))
    row = prop(p, "ka")
    assert row["body"]["access"] == a1
    assert row["body"]["access"]["commit"] == true
    assert row["body"]["mode"] == prop(p1, "ka")["body"]["mode"]
    assert ask(p, row["ask"])["access"]["proposed"] == a1
  end

  test "C52: Cancel on the card resolves the proposal", %{h: h} do
    assert spawn_call(h, 9, %{"task" => "v1", "name" => "c", "access" => %{"write" => ["src/**"]}})["ok"]
    p = await(h, &(prop(&1, "c") != nil and ask(&1, prop(&1, "c")["ask"]) != nil))
    card = ask(p, prop(p, "c")["ask"])
    {:ok, evs, _} = Tools.answer_start_card(p, @topic, card, "cancel", "2024-11-20T00:01:00Z")
    assert Enum.find(evs, &(&1["type"] == "session.proposal_resolved"))["payload"]["outcome"] == "cancelled"
    assert :ignore == Tools.answer_start_card(p, @topic, card, "edit", "2024-11-20T00:01:00Z")
  end

  test "TS root.ts:1159: a Start card cancelled with hub_ask_cancel resolves its proposal", %{h: h} do
    assert spawn_call(h, 20, %{"task" => "v1", "name" => "k", "access" => %{"write" => ["src/**"]}})["ok"]
    p = await(h, &(prop(&1, "k") != nil and ask(&1, prop(&1, "k")["ask"]) != nil))
    id = prop(p, "k")["ask"]
    frame = %{"t" => "tool_req", "req_id" => req(21), "tool" => "hub_ask_cancel", "args" => %{"id" => id}, "session_id" => @root, "cwd" => "/w", "edge" => "ws1"}
    assert %{"ok" => true} = ToolHandler.handle(frame, server: h)
    p = await(h, &(prop(&1, "k")["state"] == "resolved"))
    assert prop(p, "k")["outcome"] == "cancelled"
  end

  test "C41: a failed start keeps the proposal open with a Retry/Stop card", %{h: h} do
    assert spawn_call(h, 10, %{"task" => "v1", "name" => "f", "access" => %{"write" => ["src/**"]}})["ok"]
    p = await(h, &(prop(&1, "f") != nil and ask(&1, prop(&1, "f")["ask"]) != nil))
    row = prop(p, "f")
    # by the time Lili taps Start the proposal's host has no link: the launch cannot route
    p = Projection.Db.update(p, "proposals", row["id"], %{"body" => Map.put(row["body"], "host", "ghost")})
    {:ok, evs, out} = Tools.answer_start_card(p, @topic, ask(p, row["ask"]), "start", "2024-11-20T00:01:00Z")
    assert out["text"] =~ "Retry / Stop"
    new = Enum.find(evs, &(&1["type"] == "ask.created"))["payload"]
    assert Enum.map(new["options"], & &1["id"]) == ~w(retry stop)
    assert new["access"]["proposal"] == row["id"] and is_binary(new["access"]["failed"])
    refute Enum.any?(evs, &(&1["type"] in ~w(session.spawned session.proposal_resolved)))
    assert Enum.find(evs, &(&1["type"] == "session.proposal_revised"))["payload"]["ask"] == new["id"]
  end

  test "start_card_followups: an answered start card yields the start events; other answers none", %{h: h} do
    assert spawn_call(h, 11, %{"task" => "v1", "name" => "k", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})["ok"]
    p = await(h, &(prop(&1, "k") != nil and ask(&1, prop(&1, "k")["ask"]) != nil))
    id = prop(p, "k")["ask"]
    ans = %{"id" => "ans", "type" => "ask.answered", "topic" => @topic, "ts" => "2024-11-20T00:02:00Z", "payload" => %{"ask" => id, "answer" => %{"option" => "start"}}}
    evs = Tools.start_card_followups(p, @topic, [ans])
    assert Enum.any?(evs, &(&1["type"] == "session.spawned"))
    assert [] == Tools.start_card_followups(p, @topic, [put_in(ans, ["payload", "ask"], "nope")])
  end

  describe "Starts bounds" do
    test "within? and routine" do
      assert Starts.within?(%{"write" => ["src/a/**"]}, %{"write" => ["src/**"]})
      refute Starts.within?(%{"write" => ["lib/**"]}, %{"write" => ["src/**"]})
      refute Starts.within?(%{"commit" => true}, %{"write" => []})
      assert {true, []} = Starts.routine(%{"write" => ["src/**"], "commit" => true}, "build", nil, "/w")
      assert {false, [_ | _]} = Starts.routine(%{"write" => [".git/**"]}, "build", nil, "/w")
      assert {false, [_ | _]} = Starts.routine(%{"write" => ["**"]}, "build", nil, "/w")
      assert {false, [_ | _]} = Starts.routine(%{"write" => ["/elsewhere/x"]}, "build", nil, "/w")
      assert {true, []} = Starts.routine(%{"write" => ["/data/proj/lab/x"]}, "build", nil, "/w", %{extra_roots: ["/data/proj/lab"]})
      assert Starts.routine_roots(["/data/proj/lab/", "/a/b", "/x/../y/z", "/h/me/u"], "/h/me/u") == ["/data/proj/lab"]
    end
  end

  test "M3: an unnamed re-proposal of the same task revises the open Start card", %{h: h} do
    r1 = spawn_call(h, 20, %{"task" => "edit src", "access" => %{"write" => ["src/**"]}})
    assert r1["details"]["access_pending"] == true
    p = await(h, &(length(Projection.rows(&1, "proposals")) == 1))
    [row] = Projection.rows(p, "proposals")
    r2 = spawn_call(h, 21, %{"task" => "Edit  src ", "access" => %{"write" => ["src/**", "test/**"]}})
    assert r2["ok"], inspect(r2)
    p = await(h, &(match?([%{"body" => %{"access" => %{"write" => [_, _]}}}], Projection.rows(&1, "proposals"))))
    assert [%{"id" => id}] = Projection.rows(p, "proposals")
    assert id == row["id"]
  end

  test "pre-spawn coverage: a task naming paths outside the planned access warns once", %{h: h} do
    r = spawn_call(h, 22, %{"task" => "fix /elsewhere/repo/a.py then commit", "name" => "c", "access" => %{"write" => ["src/**"]}})
    assert r["ok"], inspect(r)
    assert r["text"] =~ "Not covered by the planned access"
    assert "writes /elsewhere/repo/a.py" in r["details"]["not_covered"]
    assert "commits" in r["details"]["not_covered"]
    p = await(h, &(prop(&1, "c") != nil))
    assert prop(p, "c")["body"]["not_covered"] != nil
  end
end
