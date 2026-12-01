defmodule Polianka.Worktrees.PruneTest do
  @moduledoc """
  The idle prune of polianka worktrees. decide/1 keeps a tree that fails any check. A dry run lists the merged,
  clean, idle trees and moves nothing. Apply moves those trees and their git admin entries into the trash and keeps
  their branches; dirty, unmerged, busy, active-session and young work stays where it is.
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

  test "a tree younger than the idle threshold is kept", c do
    setup_one(c)
    res = run(c, apply: false, now: System.system_time(:second))

    assert Enum.all?(res.rows, &(&1.verdict == :keep))
    assert Enum.find(res.rows, &(&1.name == "done")).reason =~ "under 2"
  end

  test "a tree whose owner session cannot be found is kept", c do
    setup_one(c)
    res = run(c, apply: false, now: now_plus(4), session: fn _, _ -> nil end)

    assert Enum.find(res.rows, &(&1.name == "done")).reason =~ "owner session not found"
  end

  test "a tree a running process works in is kept", c do
    t = setup_one(c)
    # the port belongs to this test process: it closes when the test ends, and `read` exits on the closed stdin
    port = Port.open({:spawn_executable, System.find_executable("sh")}, [:binary, args: ["-c", "read x"], cd: t.done])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    Polianka.TestWait.until(fn -> File.read_link("/proc/#{os_pid}/cwd") == {:ok, Trees.real(t.done)} end)

    res = run(c, apply: false, now: now_plus(4))

    assert Enum.find(res.rows, &(&1.name == "done")).reason =~ "runs in the tree"
  end

  test "a dry run moves nothing; apply deletes the idle trees in place, keeps their branches, and writes the plan before the first delete",
       c do
    t = setup_trees(c)
    dry = run(c, apply: false, now: now_plus(4))
    rows = Map.new(dry.rows, &{&1.name, &1})

    assert rows["done"].verdict == :prune and rows["done"].action == "dry run"
    assert rows["done2"].verdict == :prune
    assert rows["dirty"].verdict == :keep and rows["dirty"].reason =~ "uncommitted"
    assert rows["live"].verdict == :keep and rows["live"].reason =~ "owner session is working"
    assert rows["wip"].verdict == :keep and rows["wip"].reason =~ "not merged", inspect(rows["wip"])
    refute Map.has_key?(rows, "orphan")
    assert dry.removed == 0
    assert File.dir?(t.done) and File.dir?(t.done2)
    assert branch_exists?(c, "polianka/wt/t1/done")

    dry_plan = File.read!(dry.plan)
    assert dry_plan =~ "verdict\taction\trepo"
    assert dry_plan =~ "prune\tdry run\t"
    assert dry_plan =~ "keep\tkept\t"

    res =
      run(c,
        apply: true,
        now: now_plus(4),
        on_manifest: fn plan ->
          send(self(), {:manifest, plan, File.read!(plan), File.dir?(t.done), File.dir?(t.done2)})
        end
      )

    # the manifest is the plan file, written with both trees still in place
    assert_received {:manifest, plan, body, done_there?, done2_there?}
    assert plan == res.plan
    assert body =~ "to remove"
    refute body =~ "removed, branch kept"
    assert done_there? and done2_there?

    assert res.removed == 2
    refute File.exists?(t.done)
    refute File.exists?(t.done2)
    refute File.dir?(Path.join([c.repo, ".git", "worktrees", "done"]))
    refute git!(c.repo, ["worktree", "list", "--porcelain"]) =~ "dev/worktrees/done\n"
    assert branch_exists?(c, "polianka/wt/t1/done")
    assert branch_exists?(c, "polianka/wt/t1/done2")
    refute File.exists?(Path.join(c.root, "worktree-prune-trash"))

    assert File.dir?(t.dirty) and branch_exists?(c, "polianka/wt/t1/dirty")
    assert File.dir?(t.live) and branch_exists?(c, "polianka/wt/t1/live")
    assert File.dir?(t.wip) and branch_exists?(c, "polianka/wt/t1/wip")
    # a branch with no tree is never a candidate
    assert branch_exists?(c, "polianka/wt/t1/orphan")
    assert File.read!(res.plan) =~ "removed, branch kept"
  end

  test "a run out of time budget keeps the trees it has not checked and deletes nothing", c do
    t = setup_pair(c)
    res = run(c, apply: true, now: now_plus(4), budget_ms: 0)

    assert res.removed == 0
    assert File.dir?(t.done) and branch_exists?(c, "polianka/wt/t1/done")
    assert File.dir?(t.done2) and branch_exists?(c, "polianka/wt/t1/done2")
    done = Enum.find(res.rows, &(&1.name == "done"))
    assert done.verdict == :keep
    assert done.reason == "not checked: time budget used up"
  end

  test "run_bounded returns the outcome when the run ends within the wait", c do
    t = setup_pair(c)

    assert {:done, res} =
             Prune.run_bounded(
               [
                 repos: [c.repo],
                 root: c.root,
                 idle_days: 2,
                 session: &fake_session/2,
                 apply: true,
                 now: now_plus(4),
                 only: ["done"]
               ],
               60_000
             )

    assert res.removed == 1
    refute File.dir?(t.done)
    assert branch_exists?(c, "polianka/wt/t1/done")
    assert File.dir?(t.done2)
    assert Enum.map(res.rows, & &1.name) == ["done"]
  end

  test "run_bounded stops waiting but the run goes on and writes its outcome to the plan", c do
    t = setup_one(c)

    slow = fn topic, sid ->
      Process.sleep(300)
      fake_session(topic, sid)
    end

    assert {:running, _plan} =
             Prune.run_bounded(
               [
                 repos: [c.repo],
                 root: c.root,
                 idle_days: 2,
                 session: slow,
                 apply: true,
                 now: now_plus(4),
                 only: ["done"]
               ],
               0
             )

    Polianka.TestWait.until(fn -> not File.dir?(t.done) end, 30_000)

    Polianka.TestWait.until(
      fn ->
        Path.join([c.root, "log", "worktree-prune", "*.tsv"])
        |> Path.wildcard()
        |> Enum.any?(&(File.read!(&1) =~ "removed, branch kept"))
      end,
      30_000
    )

    assert branch_exists?(c, "polianka/wt/t1/done")
  end

  test "the periodic run's last summary is kept for the hub health report", c do
    summary = %{
      at: "2026-01-01T00:00:00Z",
      apply: false,
      checked: 3,
      to_prune: 1,
      removed: 0,
      removed_names: [],
      failed: [],
      plan: c.root
    }

    GenServer.cast(Prune, {:last, summary})
    assert Prune.status() == summary
  end

  test "an ignored file outside the build cache keeps its tree", c do
    t = setup_pair(c)
    exclude!(c, ["notes.txt"])
    File.write!(Path.join(t.done, "notes.txt"), "keep\n")
    res = run(c, apply: true, now: now_plus(4))

    done = Enum.find(res.rows, &(&1.name == "done"))
    assert done.verdict == :keep
    assert done.reason =~ "ignored files outside the build cache: notes.txt"
    assert File.read!(Path.join(t.done, "notes.txt")) == "keep\n"
    assert res.removed == 1
  end

  test "build cache files go with the tree and a symlink's target survives", c do
    t = setup_one(c)
    exclude!(c, ["_build/", "deps"])
    File.mkdir_p!(Path.join(t.done, "_build"))
    File.write!(Path.join([t.done, "_build", "x.beam"]), "beam\n")
    outside = Path.join(c.root, "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "keep.txt"), "keep\n")
    File.ln_s!(outside, Path.join(t.done, "deps"))
    res = run(c, apply: true, now: now_plus(4))

    assert Enum.find(res.rows, &(&1.name == "done")).action == "removed, branch kept"
    refute File.exists?(t.done)
    assert File.read!(Path.join(outside, "keep.txt")) == "keep\n"
  end

  test "a tree that cannot be fully deleted keeps its git link and admin entry", c do
    t = setup_pair(c)
    exclude!(c, ["_build/"])
    locked = Path.join([t.done, "_build", "locked"])
    File.mkdir_p!(locked)
    File.write!(Path.join(locked, "x.beam"), "beam\n")
    File.chmod!(locked, 0o555)
    on_exit(fn -> File.chmod(locked, 0o755) end)
    res = run(c, apply: true, now: now_plus(4))

    assert Enum.find(res.rows, &(&1.name == "done")).action =~ "remove failed"
    assert File.exists?(Path.join(t.done, ".git"))
    assert File.dir?(Path.join([c.repo, ".git", "worktrees", "done"]))
    assert git!(c.repo, ["worktree", "list", "--porcelain"]) =~ "dev/worktrees/done"
    assert branch_exists?(c, "polianka/wt/t1/done")
    assert res.removed == 1, inspect(Enum.map(res.rows, &{&1.name, &1.verdict, &1.action, &1.reason}))
  end

  test "a pruned tree comes back on its kept branch, with its committed files", c do
    t = setup_pair(c)
    File.write!(Path.join(t.done, "x.txt"), "done\n")
    commit!(t.done, "add x.txt")
    merge!(c, "done")
    tip = c.repo |> git!(["rev-parse", "polianka/wt/t1/done"]) |> String.trim()
    res = run(c, apply: true, now: now_plus(4))
    assert res.removed == 2
    refute File.dir?(t.done)

    assert {:ok, _} = wt(ctx_for("gone1", "build", c), %{"op" => "create", "name" => "done", "purpose" => "fix"})
    assert git!(t.done, ["rev-parse", "--abbrev-ref", "HEAD"]) |> String.trim() == "polianka/wt/t1/done"
    assert File.read!(Path.join(t.done, "x.txt")) == "done\n"
    assert git!(t.done, ["rev-parse", "HEAD"]) |> String.trim() == tip
    assert git!(t.done, ["status", "--porcelain"]) == ""
  end

  # done, dirty, live and done2 sit on the main tip: their branches are merged already, so each costs one git call
  defp setup_trees(c) do
    done = worktree!(c, "gone1", "done")
    dirty = worktree!(c, "gone3", "dirty")
    File.write!(Path.join(dirty, "scratch.txt"), "s\n")
    live = worktree!(c, "live-#{System.unique_integer([:positive])}", "live")
    done2 = worktree!(c, "gone4", "done2")
    wip = tree!(c, "gone2", "wip", "y.txt")
    git!(c.repo, ["branch", "polianka/wt/t1/orphan", "main"])
    %{done: done, dirty: dirty, live: live, done2: done2, wip: wip}
  end

  defp setup_one(c) do
    %{done: worktree!(c, "gone1", "done")}
  end

  defp setup_pair(c) do
    done = worktree!(c, "gone1", "done")
    done2 = worktree!(c, "gone4", "done2")
    %{done: done, done2: done2}
  end

  defp run(c, opts) do
    defaults = [repos: [c.repo], root: c.root, idle_days: 2, session: &fake_session/2]
    Prune.run(Keyword.merge(defaults, opts))
  end

  # the owner rows the trees were made under: gone* sessions are complete, live-* is still working
  defp fake_session(_topic, sid) do
    last = System.system_time(:second) |> DateTime.from_unix!() |> DateTime.to_iso8601()

    cond do
      String.starts_with?(sid, "live-") -> %{"status" => "working", "last_activity_at" => last}
      String.starts_with?(sid, "gone") -> %{"status" => "complete", "last_activity_at" => last}
      true -> nil
    end
  end

  # the clock four days on: every tree's last commit and session are then past the 2-day threshold
  defp now_plus(days), do: System.system_time(:second) + days * @day

  # plain git for the tree and its commit, and the owner line written the way create writes it; no hub
  # call here, since a hub create or commit makes setup take minutes under load (the hub path has its own tests)
  # a tree on the main tip with its owner line, as create writes it; one git call
  defp worktree!(c, sid, name) do
    path = Path.join([c.repo, "dev", "worktrees", name])
    File.mkdir_p!(Path.dirname(path))
    git!(c.repo, ["worktree", "add", "-q", "-b", "polianka/wt/t1/#{name}", path, "main"])
    Git.write_owner(path, sid, "t1", %{"purpose" => "fix", "created" => DateTime.utc_now() |> DateTime.to_iso8601()})
    assert Git.owner(path) == sid
    path
  end

  # a worktree with one unmerged commit of its own
  defp tree!(c, sid, name, file) do
    path = worktree!(c, sid, name)
    File.write!(Path.join(path, file), "#{name}\n")
    commit!(path, "add #{file}")
    path
  end

  defp commit!(path, message) do
    git!(path, ["add", "-A"])
    git!(path, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", message])
  end

  defp merge!(c, name), do: git!(c.repo, ["merge", "--ff-only", "polianka/wt/t1/#{name}"])

  # the repo's shared exclude list, so these names count as ignored in every tree
  defp exclude!(c, names) do
    File.mkdir_p!(Path.join([c.repo, ".git", "info"]))
    File.write!(Path.join([c.repo, ".git", "info", "exclude"]), Enum.map_join(names, "", &"#{&1}\n"))
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  # creates and commits run git on NFS under 8-BEAM load; keep the 10 s default from replying "still running"
  defp ctx_for(sid, role, c), do: Ctx.build(sid, "t1", c.repo, role, wt_root: c.root, emit: c.emit, budget_ms: 120_000)

  defp branch_exists?(c, branch) do
    Git.test(c.repo, ["rev-parse", "--verify", "-q", "refs/heads/#{branch}"], lock: false) == {:ok, true}
  end

  defp git!(dir, args) do
    {:ok, out} = Git.run(dir, args, lock: false)
    out
  end
end
