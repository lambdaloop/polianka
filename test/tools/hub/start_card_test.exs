defmodule Polianka.Tools.Hub.StartCardTest do
  @moduledoc "G21/G22/G23/G31/C41/C52: hub_spawn start cards, routine bounds, proposals, start failure."
  use ExUnit.Case, async: false
  alias Polianka.Projection
  alias Polianka.Projection.Inbox
  alias Polianka.Test.ToolHost
  alias Polianka.Tools.Hub
  alias Polianka.Tools.Hub.Starts
  alias Polianka.TopicLink.Catalog
  alias PoliankaWeb.Components.StartCard

  @moduletag :tmp_dir
  @topic "tp_start"
  @root "s_root"

  setup %{tmp_dir: dir} = tags do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "t", folder: "/w", settings: tags[:settings] || %{})

    for ev <- tags[:seed] || [],
        do: {:ok, _} = Polianka.Topic.append(@topic, [Map.drop(ev, ["seq", "rowid", "received_at"])])

    %{h: @topic}
  end

  defp spawn_call(h, n, args, extra \\ %{}) do
    args = Map.put_new(args, "brief", "what it is for, what done means, what is out of scope")
    ToolHost.call(h, n, "hub_spawn", args, Map.get(extra, "session_id", @root), Map.delete(extra, "session_id"))
  end

  # the topic folds its own events synchronously: the projection is current at once
  defp await(h, f, tries \\ 200) do
    p = ToolHost.projection(h)

    cond do
      f.(p) ->
        p

      tries == 0 ->
        flunk("state never reached")

      true ->
        Process.sleep(5)
        await(h, f, tries - 1)
    end
  end

  defp prop(p, name), do: Enum.find(Projection.rows(p, "proposals"), &(&1["name"] == name))
  defp ask(p, id), do: Enum.find(Projection.rows(p, "asks"), &(&1["id"] == id))

  test "a fresh start card opens in the start card popup", %{h: h} do
    r = spawn_call(h, 1, %{"task" => "edit src", "name" => "pop", "access" => %{"write" => ["src/**"]}})
    assert r["ok"], inspect(r)
    aid = r["details"]["ask"]
    await(h, &(ask(&1, aid) != nil))
    assert {:ok, v} = StartCard.load(aid, topic: @topic)
    assert v.name == "pop"
    assert {:ok, _} = StartCard.load(aid, node: @root)
  end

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

  test "G22: even a routine start (template access) waits on the start card", %{h: h} do
    r = spawn_call(h, 2, %{"task" => "read", "name" => "r"})
    assert r["details"]["access_pending"] == true
    refute_received {:pushed, _}
  end

  test "G22: a start without a brief is refused and nothing launches", %{h: h} do
    r = spawn_call(h, 3, %{"task" => "read", "name" => "r", "brief" => " "})
    refute r["ok"]
    assert r["text"] =~ "brief is required"
    refute_received {:pushed, _}
  end

  test "the start's brief lands on the new session's card", %{h: h} do
    r =
      spawn_call(h, 5, %{"task" => "read", "name" => "b", "start" => true, "brief" => "reads the logs"}, %{
        "actor" => "human",
        "start_card" => true
      })

    sid = r["details"]["session"]
    p = await(h, &(Polianka.Projection.Db.get(&1, "session_cards", sid) != nil))
    assert Polianka.Projection.Db.get(p, "session_cards", sid)["brief"] == "reads the logs"
  end

  test "G22: Lili's Start on the start card launches at once", %{h: h} do
    r =
      spawn_call(h, 4, %{"task" => "read", "name" => "r", "start" => true}, %{"actor" => "human", "start_card" => true})

    assert r["details"]["launch"] == true
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
  end

  test "G22: the manager in a turn Lili began still waits on the start card", %{h: h} do
    r = spawn_call(h, 6, %{"task" => "read", "name" => "m", "start" => true}, %{"actor" => "human"})
    assert r["details"]["access_pending"] == true
    refute_received {:pushed, _}
  end

  @tag seed: [
         %{
           "id" => "sp",
           "seq" => 1,
           "rowid" => 1,
           "type" => "session.spawned",
           "topic" => "tp_start",
           "ts" => "2024-11-20T00:00:00Z",
           "received_at" => "2024-11-20T00:00:00Z",
           "payload" => %{
             "session" => %{
               "id" => "s_kid",
               "name" => "kid",
               "parent" => "s_root",
               "mode" => "build",
               "status" => "idle",
               "access" => %{"write" => ["/data/x/**", "dev/specs/**"], "network" => "on", "commit" => true}
             }
           }
         }
       ]
  test "a start card is Lili's even when the topic lets the manager decide access; the manager can't Start it", %{
    h: h
  } do
    Polianka.Config.put_test(:approval_mode_default, "manager_all")
    on_exit(fn -> Polianka.Config.delete_test(:approval_mode_default) end)

    r = spawn_call(h, 1, %{"task" => "rename", "name" => "rn"})
    assert r["text"] =~ "waits for Lili"
    p = await(h, &(prop(&1, "rn") != nil))
    a = await(h, &(ask(&1, prop(p, "rn")["ask"]) != nil)) |> ask(prop(p, "rn")["ask"])
    refute a["route"] == "manager"
    refute Inbox.manager_routed?(a)
    assert [_] = Inbox.for_lili([a])

    # a card stamped for the manager before this change is still Lili's
    assert Inbox.start_card?(Map.put(a, "route", "manager"))
    refute Inbox.manager_routed?(put_in(a, ["access", "route"], "manager"))
    # a failed start's Retry/Stop card keeps its route
    assert Inbox.manager_routed?(%{
             "route" => "manager",
             "access" => %{"op" => "start", "failed" => "x"}
           })

    r2 = ToolHost.call(h, 2, "hub_approve", %{"ask" => a["id"], "option" => "start"}, @root)
    refute r2["ok"]
    assert r2["text"] =~ "only Lili starts a session"
    refute_received {:pushed, %{"cmd" => %{"op" => "spawn"}}}
  end

  test "G23: even access within the parent's waits on the start card", %{h: h} do
    r =
      spawn_call(h, 4, %{"task" => "edit data", "name" => "g", "access" => %{"write" => ["/data/x/y"]}}, %{
        "session_id" => "s_kid",
        "actor" => "human"
      })

    assert r["details"]["access_pending"] == true, inspect(r)
    refute_received {:pushed, _}

    r =
      spawn_call(h, 5, %{"task" => "edit other", "name" => "g2", "access" => %{"write" => ["/data/z/**"]}}, %{
        "session_id" => "s_kid",
        "actor" => "human"
      })

    assert r["details"]["access_pending"] == true, inspect(r)
  end

  test "G31/C52: respawn revises; an agent cannot start; Lili's card Start launches and resolves", %{h: h} do
    assert spawn_call(h, 6, %{"task" => "v1", "name" => "w", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})[
             "ok"
           ]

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
    assert {:ok, evs, out} = Hub.answer_start_card(p, @topic, card, "start", "2024-11-20T00:01:00Z")
    assert out["details"]["launch"] == true
    types = Enum.map(evs, & &1["type"])
    assert "session.spawned" in types
    res = Enum.find(evs, &(&1["type"] == "session.proposal_resolved"))
    assert res["payload"]["outcome"] == "started" and res["payload"]["proposal"] == row["id"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
  end

  test "start card: v1 -> v2 (access only) -> Start launches with the task as first turn", %{h: h} do
    assert spawn_call(h, 30, %{
             "task" => "redesign the composer",
             "name" => "cr",
             "access" => %{"write" => ["src/**"]},
             "host" => "ws1"
           })["ok"]

    await(h, &(prop(&1, "cr") != nil))
    r = spawn_call(h, 31, %{"name" => "cr", "access" => %{"write" => ["src/**", "lib/**"]}, "host" => "ws1"})
    assert r["details"]["version"] == 2, inspect(r)
    p = await(h, &(prop(&1, "cr")["version"] == 2 and ask(&1, prop(&1, "cr")["ask"]) != nil))
    row = prop(p, "cr")
    assert row["body"]["task_md"] == "redesign the composer"
    {:ok, evs, _} = Hub.answer_start_card(p, @topic, ask(p, row["ask"]), "start", "2024-11-20T00:01:00Z")
    sp = Enum.find(evs, &(&1["type"] == "session.spawned"))["payload"]
    assert sp["spawn"]["task"] == "redesign the composer"
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn", "spawn" => %{"task" => "redesign the composer"}}}}
    # the edge sends the task card as the first message exactly when the spawn carries a task
    assert Polianka.Edge.Runtime.kickoff?(%{"spawn" => sp["spawn"]})
  end

  test "revision: task_edits patch the waiting task instead of resending it", %{h: h} do
    assert spawn_call(h, 40, %{
             "task" => "redesign the composer bar",
             "name" => "te",
             "access" => %{"write" => ["src/**"]},
             "host" => "ws1"
           })["ok"]

    await(h, &(prop(&1, "te") != nil))

    r =
      spawn_call(h, 41, %{"name" => "te", "task_edits" => [%{"old" => "composer", "new" => "status"}], "host" => "ws1"})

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

    r =
      spawn_call(h, 44, %{"name" => "ka", "task_edits" => [%{"old" => "card", "new" => "card well"}], "host" => "ws1"})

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
    {:ok, evs, _} = Hub.answer_start_card(p, @topic, card, "cancel", "2024-11-20T00:01:00Z")
    assert Enum.find(evs, &(&1["type"] == "session.proposal_resolved"))["payload"]["outcome"] == "cancelled"
    assert :ignore == Hub.answer_start_card(p, @topic, card, "edit", "2024-11-20T00:01:00Z")
  end

  test "TS root.ts:1159: a Start card cancelled with hub_ask_cancel resolves its proposal", %{h: h} do
    assert spawn_call(h, 20, %{"task" => "v1", "name" => "k", "access" => %{"write" => ["src/**"]}})["ok"]
    p = await(h, &(prop(&1, "k") != nil and ask(&1, prop(&1, "k")["ask"]) != nil))
    id = prop(p, "k")["ask"]
    assert %{"ok" => true} = ToolHost.call(h, 21, "hub_ask_cancel", %{"id" => id}, @root)
    p = await(h, &(prop(&1, "k")["state"] == "resolved"))
    assert prop(p, "k")["outcome"] == "cancelled"
  end

  test "C41: a failed start keeps the proposal open with a Retry/Stop card", %{h: h} do
    assert spawn_call(h, 10, %{"task" => "v1", "name" => "f", "access" => %{"write" => ["src/**"]}})["ok"]
    p = await(h, &(prop(&1, "f") != nil and ask(&1, prop(&1, "f")["ask"]) != nil))
    row = prop(p, "f")
    # by the time Lili taps Start the proposal's host has no link: the launch cannot route
    p = Projection.Db.update(p, "proposals", row["id"], %{"body" => Map.put(row["body"], "host", "ghost")})
    {:ok, evs, out} = Hub.answer_start_card(p, @topic, ask(p, row["ask"]), "start", "2024-11-20T00:01:00Z")
    assert out["text"] =~ "Retry / Stop"
    new_ev = Enum.find(evs, &(&1["type"] == "ask.created"))
    new = new_ev["payload"]
    assert Enum.map(new["options"], & &1["id"]) == ~w(retry stop)
    assert new["route"] == "manager"
    assert new["access"]["proposal"] == row["id"] and is_binary(new["access"]["failed"])
    refute Enum.any?(evs, &(&1["type"] in ~w(session.spawned session.proposal_resolved)))
    assert Enum.find(evs, &(&1["type"] == "session.proposal_revised"))["payload"]["ask"] == new["id"]
    # the card is a real event in the topic, as the spawn path writes it, so hub_approve finds it
    {:ok, _} = Polianka.Topic.append(@topic, [Map.drop(new_ev, ["seq", "rowid", "received_at"])])
    assert ToolHost.call(h, 12, "hub_approve", %{"ask" => new["id"], "option" => "retry"}, @root)["ok"]
  end

  test "start_card_followups: an answered start card yields the start events; other answers none", %{h: h} do
    assert spawn_call(h, 11, %{"task" => "v1", "name" => "k", "access" => %{"write" => ["src/**"]}, "host" => "ws1"})[
             "ok"
           ]

    p = await(h, &(prop(&1, "k") != nil and ask(&1, prop(&1, "k")["ask"]) != nil))
    id = prop(p, "k")["ask"]

    ans = %{
      "id" => "ans",
      "type" => "ask.answered",
      "topic" => @topic,
      "ts" => "2024-11-20T00:02:00Z",
      "payload" => %{"ask" => id, "answer" => %{"option" => "start"}}
    }

    evs = Hub.start_card_followups(p, @topic, [ans])
    assert Enum.any?(evs, &(&1["type"] == "session.spawned"))
    assert [] == Hub.start_card_followups(p, @topic, [put_in(ans, ["payload", "ask"], "nope")])
  end

  defp answer_start(h, name, ev_id) do
    spawn_call(h, 50, %{"task" => "v1", "name" => name, "access" => %{"write" => ["src/**"]}, "host" => "ws1"})
    p = await(h, &(prop(&1, name) != nil and ask(&1, prop(&1, name)["ask"]) != nil))
    ask_id = prop(p, name)["ask"]

    ans = %{
      "id" => ev_id,
      "type" => "ask.answered",
      "topic" => @topic,
      "ts" => "2024-11-20T00:02:00Z",
      "payload" => %{"ask" => ask_id, "answer" => %{"option" => "start"}}
    }

    {:ok, _} = Polianka.Topic.append(@topic, [ans])
  end

  test "Lili's Start answer launches through the topic's own server", %{h: h} do
    answer_start(h, "own", "ans_own")
    p = await(h, &(prop(&1, "own")["state"] != "open"))
    assert prop(p, "own")["state"] == "resolved"
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
  end

  test "the hub's copy of a node-owned topic leaves a start answer to the node", %{h: h} do
    store = ToolHost.store()
    Polianka.Config.put_test(:test_topic_link_owner, enabled: true, store: store)
    on_exit(fn -> Polianka.Config.delete_test(:test_topic_link_owner) end)
    :ok = Catalog.put(store, @topic, Catalog.moved_row("m1", 1, "slug", "/work"))
    answer_start(h, "hubcopy", "ans_hub")
    Process.sleep(300)
    p = ToolHost.projection(h)
    assert prop(p, "hubcopy")["state"] == "open"
    refute_received {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    refute Enum.any?(Projection.rows(p, "asks"), &(get_in(&1, ["access", "failed"]) != nil))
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

      assert {true, []} =
               Starts.routine(%{"write" => ["/data/proj/lab/x"]}, "build", nil, "/w", %{extra_roots: ["/data/proj/lab"]})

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
    p = await(h, &match?([%{"body" => %{"access" => %{"write" => [_, _]}}}], Projection.rows(&1, "proposals")))
    assert [%{"id" => id}] = Projection.rows(p, "proposals")
    assert id == row["id"]
  end

  test "pre-spawn coverage: a task naming paths outside the planned access warns once", %{h: h} do
    r =
      spawn_call(h, 22, %{
        "task" => "fix /elsewhere/repo/a.py then commit",
        "name" => "c",
        "access" => %{"write" => ["src/**"]}
      })

    assert r["ok"], inspect(r)
    assert r["text"] =~ "Not covered by the planned access"
    assert "writes /elsewhere/repo/a.py" in r["details"]["not_covered"]
    assert "commits" in r["details"]["not_covered"]
    p = await(h, &(prop(&1, "c") != nil))
    assert prop(p, "c")["body"]["not_covered"] != nil
  end
end
