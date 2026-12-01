defmodule Polianka.Worktrees.PruneDecideTest do
  @moduledoc """
  decide/1 and decide_cheap/1 of the idle prune: pure checks over the facts of one tree, no git and no fixtures.
  """
  use ExUnit.Case, async: true

  alias Polianka.Worktrees.Prune

  describe "decide/1" do
    test "prunes a merged, clean, idle tree" do
      assert {:prune, reason} = Prune.decide(facts())
      assert reason =~ "merged, clean"
    end

    test "keeps a tree that fails any one check, with the reason" do
      cases = [
        {%{prunable: true}, "prunable"},
        {%{dir?: false}, "directory missing"},
        {%{admin: nil}, "no git admin entry"},
        {%{clean: nil}, "git status failed"},
        {%{clean: false}, "uncommitted"},
        {%{ignored: nil}, "cannot list ignored files"},
        {%{ignored: ["notes.txt", "_build"]}, "ignored files outside the build cache"},
        {%{busy: nil}, "cannot list processes"},
        {%{busy: [123]}, "runs in the tree"},
        {%{git_busy: true}, "git operation"},
        {%{session: :missing}, "owner session not found"},
        {%{session: %{status: "working", idle_days: 9.0}}, "owner session is working"},
        {%{session: %{status: "complete", idle_days: nil}}, "no activity time"},
        {%{head: nil}, "HEAD unreadable"},
        {%{landed: false}, "not merged"},
        {%{idle_days: nil}, "no commit or session time"},
        {%{idle_days: 1.0}, "under 2"}
      ]

      for {change, why} <- cases do
        assert {:keep, reason} = Prune.decide(Map.merge(facts(), change))
        assert reason =~ why
      end
    end

    test "an idle owner session counts as done" do
      assert {:prune, _} = Prune.decide(Map.merge(facts(), %{session: %{status: "idle", idle_days: 5.0}}))
    end

    test "a tree with no owner session is judged by its commit alone" do
      assert {:prune, _} = Prune.decide(Map.merge(facts(), %{session: nil}))
    end

    test "build cache entries among the ignored files do not keep a tree" do
      assert {:prune, _} = Prune.decide(Map.merge(facts(), %{ignored: ["_build", "deps", "node_modules", "tmp"]}))
    end
  end

  describe "decide_cheap/1" do
    test "keeps a tree that the snapshot and the session already decide, without the git facts" do
      cheap =
        Map.merge(facts(), %{clean: nil, ignored: nil, session: %{status: "complete", idle_days: 0.5}, idle_days: 0.5})

      assert {:keep, "idle 0.5 days, under 2"} = Prune.decide_cheap(cheap)
    end

    test "passes a tree with no snapshot or session reason on to the git check" do
      assert Prune.decide_cheap(Map.merge(facts(), %{clean: nil, ignored: nil})) == nil
    end

    test "keeps a tree the snapshot alone decides: unmerged, busy, active or without a session" do
      cases = [
        {%{landed: false}, "not merged"},
        {%{session: %{status: "working", idle_days: 9.0}}, "owner session is working"},
        {%{session: :missing}, "owner session not found"},
        {%{busy: [123]}, "runs in the tree"},
        {%{admin: nil}, "no git admin entry"}
      ]

      for {change, reason} <- cases do
        assert {:keep, got} = Prune.decide_cheap(Map.merge(facts(), change)), inspect(change)
        assert got =~ reason
      end
    end
  end

  defp facts do
    %{
      prunable: false,
      dir?: true,
      admin: "/x/.git/worktrees/done",
      clean: true,
      busy: [],
      git_busy: false,
      ignored: [],
      owner: "s1",
      session: %{status: "complete", idle_days: 5.0},
      head: "abc",
      landed: true,
      idle_days: 5.0,
      min_idle_days: 2
    }
  end
end
