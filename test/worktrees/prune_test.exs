defmodule Polianka.Worktrees.PruneTest do
  @moduledoc """
  The periodic prune of stale polianka worktrees (spec rule 1). decide/1 keeps a tree that fails any check. A dry run
  lists the merged, clean, idle trees and removes nothing. Apply removes those trees and their merged branches, and
  keeps dirty, unmerged, live-owned, young and branch-only work.
  """
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.Prune

  @moduletag :tmp_dir
  # each test builds trees with git on NFS; under 8-BEAM load the setup alone takes up to ~60 s
  @moduletag timeout: 180_000

  @day 86_400

  setup %{tmp_dir: tmp} do
    # tmp_dir can be a symlink (test_helper moves tmp/ off NFS); git and the prune report the real path
    root = Path.join(Trees.real(tmp), "root")
    repo = Path.join(root, "polianka-elixir")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["config", "user.email", "t@example.test"])
    git!(repo, ["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-q", "-m", "init"])
    start_supervised!(Worktrees)
    {:ok, root: root, repo: repo, emit: fn _, _, _, _ -> :ok end}
  end

  describe "decide/1" do
    test "prunes a merged, clean, idle tree" do
      assert {:prune, reason} = Prune.decide(facts())
      assert reason =~ "merged, clean"
    end

    test "keeps a tree that fails any one check, with the reason" do
      cases = [
        {%{prunable: true}, "prunable"},
        {%{dir?: false}, "directory missing"},
        {%{clean: nil}, "git status failed"},
        {%{clean: false}, "uncommitted"},
        {%{owner_live: true}, "live session"},
        {%{head: nil}, "HEAD unreadable"},
        {%{landed: false}, "not merged"},
        {%{idle_days: nil}, "no commit or owner time"},
        {%{idle_days: 1.0}, "under 3"}
      ]

      for {change, why} <- cases do
        assert {:keep, reason} = Prune.decide(Map.merge(facts(), change))
        assert reason =~ why
      end
    end
  end

  test "a dry run lists the stale trees and removes nothing", c do
    t = setup_trees(c)
    res = run(c, apply: false, now: now_plus(4))
    rows = Map.new(res.rows, &{&1.name, &1})

    assert rows["done"].verdict == :prune and rows["done"].action == "dry run"
    assert rows["done2"].verdict == :prune
    assert rows["dirty"].verdict == :keep and rows["dirty"].reason =~ "uncommitted"
    assert rows["live"].verdict == :keep and rows["live"].reason =~ "live session"
    assert rows["wip"].verdict == :keep and rows["wip"].reason =~ "not merged", inspect(rows["wip"])
    refute Map.has_key?(rows, "orphan")
    assert res.removed == 0
    assert File.dir?(t.done) and File.dir?(t.done2)
    assert branch_exists?(c, "polianka/wt/t1/done")

    plan = File.read!(res.plan)
    assert plan =~ "verdict\taction\trepo"
    assert plan =~ "prune\tdry run\t"
    assert plan =~ "keep\tkept\t"
  end

  test "a merged tree younger than the idle threshold is kept", c do
    setup_trees(c)
    res = run(c, apply: false, now: System.system_time(:second))

    assert Enum.all?(res.rows, &(&1.verdict == :keep))
    assert Enum.find(res.rows, &(&1.name == "done")).reason =~ "under 3"
  end

  test "apply removes the merged, clean, idle trees and their branches, and keeps the rest", c do
    t = setup_trees(c)
    res = run(c, apply: true, now: now_plus(4))

    refute File.dir?(t.done)
    refute branch_exists?(c, "polianka/wt/t1/done")
    refute File.dir?(t.done2)
    refute branch_exists?(c, "polianka/wt/t1/done2")
    assert res.removed == 2

    assert File.dir?(t.dirty) and branch_exists?(c, "polianka/wt/t1/dirty")
    assert File.dir?(t.live) and branch_exists?(c, "polianka/wt/t1/live")
    assert File.dir?(t.wip) and branch_exists?(c, "polianka/wt/t1/wip")
    # a branch with no tree is never a candidate
    assert branch_exists?(c, "polianka/wt/t1/orphan")
    assert File.read!(res.plan) =~ "removed"
    assert [_ | _] = Path.wildcard(Path.join([c.root, "worktree-prune-trash", "**", "done"]))
  end

  test "a tree whose move to the trash fails stays in place with its branch", c do
    t = setup_trees(c)
    # a file where the trash directory must be makes the move fail before the tree is touched
    File.write!(Path.join(c.root, "worktree-prune-trash"), "not a directory\n")
    res = run(c, apply: true, now: now_plus(4))

    assert res.removed == 0
    assert File.dir?(t.done) and branch_exists?(c, "polianka/wt/t1/done")
    assert File.dir?(t.done2) and branch_exists?(c, "polianka/wt/t1/done2")
    assert Enum.find(res.rows, &(&1.name == "done")).action =~ "trash failed"
  end

  defp facts do
    %{
      prunable: false,
      dir?: true,
      clean: true,
      owner_live: false,
      head: "abc",
      landed: true,
      idle_days: 5.0,
      min_idle_days: 3
    }
  end

  defp setup_trees(c) do
    done = tree!(c, "gone1", "done", "x.txt")
    merge!(c, "done")
    dirty = tree!(c, "gone3", "dirty", "z.txt")
    merge!(c, "dirty")
    File.write!(Path.join(dirty, "scratch.txt"), "s\n")
    live_sid = "live-#{System.unique_integer([:positive])}"
    live_session!(live_sid)
    live = tree!(c, live_sid, "live", "l.txt")
    merge!(c, "live")
    done2 = tree!(c, "gone4", "done2", "d2.txt")
    merge!(c, "done2")
    wip = tree!(c, "gone2", "wip", "y.txt")
    git!(c.repo, ["branch", "polianka/wt/t1/orphan", "main"])
    %{done: done, dirty: dirty, live: live, done2: done2, wip: wip}
  end

  defp run(c, opts), do: Prune.run([repos: [c.repo], root: c.root, idle_days: 3] ++ opts)

  # the clock four days on: every tree's last commit and owner are then past the 3-day threshold
  defp now_plus(days), do: System.system_time(:second) + days * @day

  defp tree!(c, sid, name, file) do
    ctx = ctx_for(sid, "build", c)
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => name, "purpose" => "fix"})
    path = Path.join([c.repo, "dev", "worktrees", name])
    File.write!(Path.join(path, file), "#{name}\n")
    {:ok, _} = wt(ctx, %{"op" => "commit", "name" => name, "message" => "add #{file}"})
    path
  end

  defp merge!(c, name), do: git!(c.repo, ["merge", "--ff-only", "polianka/wt/t1/#{name}"])

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  # creates and commits run git on NFS under 8-BEAM load; keep the 10 s default from replying "still running"
  defp ctx_for(sid, role, c), do: Ctx.build(sid, "t1", c.repo, role, wt_root: c.root, emit: c.emit, budget_ms: 120_000)

  # a session is running while its process is registered in Polianka.Registry;
  # the process is killed when the test ends so the registration is released
  defp live_session!(sid) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(Polianka.Registry, {:session, sid}, nil)
        send(parent, :registered)
        Process.sleep(:infinity)
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(pid, :kill) end)
    sid
  end

  defp branch_exists?(c, branch) do
    Git.test(c.repo, ["rev-parse", "--verify", "-q", "refs/heads/#{branch}"], lock: false) == {:ok, true}
  end

  defp git!(dir, args) do
    {:ok, out} = Git.run(dir, args, lock: false)
    out
  end
end
