defmodule Polianka.Topic.OpsTest do
  use ExUnit.Case, async: true

  alias Polianka.Topic.Ops

  defp ev(seq, from, to, undo_of \\ nil) do
    payload = if undo_of, do: %{"from" => from, "to" => to, "undo_of" => undo_of}, else: %{"from" => from, "to" => to}
    %{"type" => "topic.renamed", "seq" => seq, "payload" => payload}
  end

  test "B200: a starting session blocks a merge and a move" do
    sessions = [%{"id" => "s1", "name" => "w", "status" => "starting"}]
    a = %{"id" => "a", "name" => "A"}
    b = %{"id" => "b", "name" => "B"}
    assert ["live_sessions_in_source"] = Ops.merge_plan(a, b, %{b_sessions: sessions})["blockers"]
    plan = Ops.move_plan(%{"folder" => "/x/from"}, "/x/to", %{sessions: sessions, to_kind: :missing, same_device: true})
    assert plan["blockers"] != []
  end

  test "no rename means nothing to undo" do
    assert Ops.rename_undo_target([]) == nil
    assert {:error, :nothing_to_undo} = Ops.rename_undo_plan("t_x", "a", [])
  end

  test "the newest rename is the undo target" do
    events = [ev(1, "a", "b"), ev(2, "b", "c")]
    assert %{"seq" => 2} = Ops.rename_undo_target(events)

    assert {:ok, %{"op" => "rename_undo", "topic" => "t_x", "from" => "c", "to" => "b", "undo_of" => 2}} =
             Ops.rename_undo_plan("t_x", "c", events)
  end

  test "an undone rename is skipped and an undo is never a target" do
    # a->b (1), b->c (2), undo of 2 (3: c->b)
    events = [ev(1, "a", "b"), ev(2, "b", "c"), ev(3, "c", "b", 2)]
    assert %{"seq" => 1} = Ops.rename_undo_target(events)
    assert {:ok, %{"to" => "a", "undo_of" => 1}} = Ops.rename_undo_plan("t_x", "b", events)
  end

  test "nothing left once every rename is undone" do
    events = [ev(1, "a", "b"), ev(2, "b", "a", 1)]
    assert {:error, :nothing_to_undo} = Ops.rename_undo_plan("t_x", "a", events)
  end

  test "a name changed since the last rename is refused" do
    assert {:error, :name_changed} = Ops.rename_undo_plan("t_x", "zzz", [ev(1, "a", "b")])
  end

  test "the plan hash is deterministic and changes with the plan" do
    {:ok, plan} = Ops.rename_undo_plan("t_x", "b", [ev(1, "a", "b")])
    assert Ops.plan_hash(plan) == Ops.plan_hash(plan)
    assert byte_size(Ops.plan_hash(plan)) == 16
    refute Ops.plan_hash(plan) == Ops.plan_hash(%{plan | "to" => "other"})
  end

  describe "merge_plan" do
    @a %{"id" => "t_a", "name" => "jcode", "archived" => 0}
    @b %{"id" => "t_b", "name" => "polianka", "archived" => 0}

    test "counts what moves and has no blockers when B is quiet" do
      facts = %{
        b_sessions: [%{"name" => "m", "is_root" => 1, "status" => "idle"}, %{"name" => "w", "status" => "complete"}],
        b_watches: [%{}, %{}],
        b_events: 40
      }

      assert %{"events" => 40, "sessions" => 2, "watches" => 2, "blockers" => []} = Ops.merge_plan(@a, @b, facts)
    end

    test "refuses itself, an archived target and live sessions in B" do
      live = %{b_sessions: [%{"name" => "w", "is_root" => 0, "status" => "working"}]}
      assert %{"blockers" => ["same_topic"]} = Ops.merge_plan(@a, @a, %{})
      assert %{"blockers" => ["target_archived"]} = Ops.merge_plan(%{@a | "archived" => 1}, @b, %{})
      assert %{"blockers" => ["live_sessions_in_source"], "live_sessions" => ["w"]} = Ops.merge_plan(@a, @b, live)
    end

    test "the plan hash changes with the plan" do
      refute Ops.plan_hash(Ops.merge_plan(@a, @b, %{b_events: 1})) ==
               Ops.plan_hash(Ops.merge_plan(@a, @b, %{b_events: 2}))
    end
  end

  describe "move_plan" do
    @row %{"id" => "t_a", "folder" => "/p/old"}
    @ok %{to_kind: :missing, same_device: true, other_folders: ["/p/other"], sessions: []}

    test "a free target on the same filesystem has no blockers" do
      assert %{"blockers" => [], "from" => "/p/old", "to" => "/p/new"} = Ops.move_plan(@row, "/p/new", @ok)
    end

    test "each precondition is its own blocker" do
      blockers = fn to, facts -> Ops.move_plan(@row, to, Map.merge(@ok, facts))["blockers"] end
      assert blockers.("/p/new", %{to_kind: :file}) == ["target_exists"]
      assert blockers.("/p/new", %{same_device: false}) == ["cross_filesystem"]
      # another topic's folder is a fine place: topics may nest and share folders
      assert blockers.("/p/other/x", %{}) == []
      assert blockers.("/p/old/x", %{}) == ["target_inside_source"]
      assert blockers.("rel", %{}) == ["target_not_absolute"]
      assert blockers.("/p/new", %{sessions: [%{"status" => "idle"}]}) == ["live_sessions"]
      assert Ops.move_plan(%{@row | "folder" => ""}, "/p/new", @ok)["blockers"] == ["no_folder"]
    end

    test "an existing folder is used, not moved onto: open sessions and filesystems don't block it" do
      facts = Map.merge(@ok, %{to_kind: :dir, same_device: false, sessions: [%{"status" => "idle"}]})
      plan = Ops.move_plan(@row, "/p/other", facts)
      assert plan["op"] == "use_folder" and plan["blockers"] == []
      assert plan["worktrees"] == [] and plan["roots"] == []
      assert Ops.move_plan(@row, "/p/new", @ok)["op"] == "move_folder"
    end

    test "a destination outside the topic's write access is flagged, not blocked, with who answers the card" do
      assert Ops.move_plan(@row, "/p/new", @ok)["needs_access"] == nil
      plan = Ops.move_plan(@row, "/q/new", Map.put(@ok, :access, :lili))
      assert plan["blockers"] == [] and plan["needs_access"] == %{"dir" => "/q", "route" => "lili"}
      assert Ops.move_plan(@row, "/q/new", Map.put(@ok, :access, :manager))["needs_access"]["route"] == "manager"
      assert Ops.move_plan(@row, "/q/new", Map.put(@ok, :access, :granted))["needs_access"] == nil
    end

    test "move_access: project roots are granted, Lili's topic grant routes to the manager, the rest to Lili" do
      root = "/srv/proj"
      assert Ops.move_access(Path.join(root, "a"), [root], []) == :granted
      assert Ops.move_access("/srv/shared/x", [root], ["/srv/shared/**"]) == :manager
      assert Ops.move_access("/srv/sharedx", [root], ["/srv/shared/**"]) == :lili
      # a grant on everything never counts as a folder grant
      assert Ops.move_access("/srv/other", [], ["/**"]) == :lili
    end

    test "inside? matches whole path segments only" do
      assert Ops.inside?("/p/other/x", "/p/other")
      assert Ops.inside?("/p/other", "/p/other")
      refute Ops.inside?("/p/others", "/p/other")
      refute Ops.inside?("/p/x", "")
    end
  end
end
