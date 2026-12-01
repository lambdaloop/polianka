defmodule Polianka.Tools.WorktreeSweepTest do
  @moduledoc """
  hub_worktree sweep (spec rule 5): one list per repo for the manager. Offered for one delete card: a tree merged into
  main, clean, owned by a session that is not running, and a merged branch with no tree. Trees with unmerged or
  uncommitted work and trees of running sessions are shown and never offered. The delete script re-checks every item
  and skips what changed since the list.
  """
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees
  alias Polianka.Worktrees.Git

  @moduletag :tmp_dir
  # each test builds five trees with git on NFS; under 8-BEAM load setup plus sweep passed 180 s once
  @moduletag timeout: 300_000

  setup %{tmp_dir: tmp} do
    # tmp_dir can be a symlink (test_helper moves tmp/ off NFS); git and the sweep report the real path
    {real, 0} = System.cmd("realpath", ["-m", tmp])
    root = Path.join(String.trim(real), "root")
    repo = Path.join(root, "polianka-elixir")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["config", "user.email", "t@example.test"])
    git!(repo, ["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-q", "-m", "init"])
    File.mkdir_p!(Path.join(repo, "scripts"))
    File.cp!(Path.expand("scripts/sweep-delete.sh"), Path.join(repo, "scripts/sweep-delete.sh"))
    start_supervised!(Worktrees)
    {:ok, root: root, repo: repo, emit: fn _, _, _, _ -> :ok end}
  end

  test "lists the sweep, and the delete run removes what the list offered and keeps the rest", c do
    trees = setup_trees(c)
    res = sweep(c)
    text = res["text"]

    assert text =~ "offer tree t1/done "
    assert text =~ "offer tree t1/done2 "
    assert text =~ "offer branch polianka/wt/t1/orphan"
    assert text =~ "uncommitted tree t1/dirty "
    assert text =~ "running tree t1/live "
    assert text =~ "unmerged tree t1/wip "
    refute text =~ "offer tree t1/dirty "
    refute text =~ "offer tree t1/live "
    refute text =~ "offer tree t1/wip "

    plan = File.read!(plan_of(res))
    assert plan =~ "polianka/wt/t1/done\t"
    assert plan =~ "polianka/wt/t1/done2\t"
    assert plan =~ "polianka/wt/t1/orphan\t"
    refute plan =~ "polianka/wt/t1/wip\t"
    refute plan =~ "polianka/wt/t1/dirty\t"
    refute plan =~ "polianka/wt/t1/live\t"

    {out, status} = run_script(c, plan_of(res))

    assert status == 0
    assert out =~ "deleted tree #{trees.done} and branch polianka/wt/t1/done"
    assert out =~ "deleted tree #{trees.done2} and branch polianka/wt/t1/done2"
    assert out =~ "deleted branch polianka/wt/t1/orphan"
    refute File.exists?(trees.done)
    refute File.exists?(trees.done2)
    refute branch_exists?(c, "polianka/wt/t1/orphan")
    assert File.dir?(trees.dirty)
    assert File.dir?(trees.live)
    assert File.dir?(trees.wip)
    assert branch_exists?(c, "polianka/wt/t1/wip")
  end


  test "a merged clean tree with no owner line is shown as old_layout and never offered", c do
    path = Path.join([c.repo, "dev", "worktrees", "noowner"])
    git!(c.repo, ["worktree", "add", "-q", "-b", "polianka/wt/t1/noowner", path, "main"])
    res = sweep(c)

    assert res["text"] =~ "old_layout tree t1/noowner "
    refute res["text"] =~ "offer tree t1/noowner"
    refute File.read!(plan_of(res)) =~ "polianka/wt/t1/noowner\t"
    assert File.dir?(path)
  end

  test "only the manager lists the sweep", c do
    res = Tools.call(ctx_for("b1", "build", c), "hub_worktree", %{"op" => "sweep"})
    assert inspect(res) =~ "manager"
  end

  test "the delete run skips an item that changed after the list", c do
    trees = setup_pair(c)
    res = sweep(c)

    # done gets a commit: its HEAD moved since the list (plain git, not the hub commit op: that op is slow under load)
    File.write!(Path.join(trees.done, "more.txt"), "m\n")
    git!(trees.done, ["add", "-A"])
    git!(trees.done, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "more"])

    # done2 changes hands: its owner line names another session
    admin = git!(trees.done2, ["rev-parse", "--absolute-git-dir"]) |> String.trim()
    File.write!(Path.join(admin, "polianka-owner"), "session someone-else\ntopic t1\n")

    {out, status} = run_script(c, plan_of(res))

    assert status == 0
    assert out =~ "skip #{trees.done}: HEAD moved since the list"
    assert out =~ "skip #{trees.done2}: owner changed since the list"
    assert out =~ "deleted branch polianka/wt/t1/orphan"
    assert File.dir?(trees.done)
    assert File.dir?(trees.done2)
  end

  # Five trees and a branch with no tree, built the way sessions build them. done, dirty and live are merged into
  # main (each from the main tip at its creation); wip is not merged; orphan is a merged branch with no tree.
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

  # done and done2 (merged, each with a tree) plus the merged orphan branch with no tree: the skip test changes
  # the two trees and expects the orphan delete to run
  defp setup_pair(c) do
    done = tree!(c, "gone1", "done", "x.txt")
    merge!(c, "done")
    done2 = tree!(c, "gone4", "done2", "d2.txt")
    merge!(c, "done2")
    git!(c.repo, ["branch", "polianka/wt/t1/orphan", "main"])
    %{done: done, done2: done2}
  end

  # a tree on the main tip with its owner line (as create writes it) and one commit of its own; plain git,
  # since the hub create and commit calls are slow under load (the hub path has its own tests)
  defp tree!(c, sid, name, file) do
    path = Path.join([c.repo, "dev", "worktrees", name])
    File.mkdir_p!(Path.dirname(path))
    git!(c.repo, ["worktree", "add", "-q", "-b", "polianka/wt/t1/#{name}", path, "main"])
    Git.write_owner(path, sid, "t1", %{"purpose" => "fix", "created" => DateTime.utc_now() |> DateTime.to_iso8601()})
    File.write!(Path.join(path, file), "#{name}\n")
    git!(path, ["add", "-A"])
    git!(path, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "add #{file}"])
    path
  end

  defp merge!(c, name), do: git!(c.repo, ["merge", "--ff-only", "polianka/wt/t1/#{name}"])

  defp sweep(c), do: elem(wt(ctx_for("m1", "manager", c), %{"op" => "sweep"}), 1)

  # the plan file path is the one named on the "Plan:" line of the list text
  defp plan_of(res), do: Regex.run(~r/Plan: (\S+?)\. Delete card/, res["text"]) |> List.last()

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

  defp run_script(c, plan) do
    System.cmd("sh", [Path.join(c.repo, "scripts/sweep-delete.sh"), plan], stderr_to_stdout: true)
  end

  defp branch_exists?(c, branch) do
    match?({_, 0}, System.cmd("git", ["-C", c.repo, "rev-parse", "--verify", "-q", "refs/heads/#{branch}"]))
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end
end
