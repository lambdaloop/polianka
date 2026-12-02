defmodule Polianka.Tools.WorktreeTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wtt_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    # the session land commit gate reads the session's access bound; this file tests the land itself, so the
    # bound is set to an empty sandbox input (commit gate passes, no sandbox)
    Application.put_env(:polianka, :test_land_check_scope_of, fn _ -> {:ok, %{sandbox: nil, roots: []}} end)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_land_check_scope_of)
      File.rm_rf(root)
    end)

    me = self()
    # git on NFS under 8-BEAM load can exceed the 10 s default: a budgeted call then replies
    # "still running" and the test races the create (the land-conflict test did)
    ctx =
      Ctx.build("s1", "t1", repo, "build",
        wt_root: root,
        budget_ms: 120_000,
        emit: fn type, sid, pl, _ -> send(me, {:emit, type, sid, pl["op"]}) end
      )

    {:ok, root: root, repo: repo, ctx: ctx}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  # a create whose repo lane answers after the create budget fails fast with create_timeout (no git
  # fallback racing the lane's own build of the same path); the lane has no spare, so the spawn is pending
  test "create fails with create_timeout when the repo lane answers after the create budget", %{
    root: root,
    repo: repo
  } do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 0, cap: 2, poll_ms: 0, sync_ms: 1, pool_dir: Path.join(root, "pool"))

    slow =
      Ctx.build("s1", "t1", repo, "build",
        wt_root: root,
        budget_ms: 120_000,
        create_wait_ms: 1,
        emit: fn _, _, _, _ -> :ok end
      )

    t0 = System.monotonic_time(:millisecond)
    assert {:error, msg} = wt(slow, %{"op" => "create", "name" => "late"})
    assert msg =~ "create_timeout"
    assert msg =~ "run the same create again"
    # fails fast: well under the 120 s budget, with room for a loaded machine (a 10 s bound flaked at 10023 ms)
    assert System.monotonic_time(:millisecond) - t0 < 60_000
  end

  defp wait_spares(repo, tries \\ 1_200) do
    st = Worktrees.status(repo)

    cond do
      Enum.any?(st.spares, fn {_, sp} -> sp.state == :ready end) -> :ok
      tries == 0 -> flunk("no spare")
      true -> Process.sleep(25) && wait_spares(repo, tries - 1)
    end
  end

  test "ctx wires hub_worktree (was: not available on this edge)", %{ctx: ctx} do
    assert is_function(ctx.worktree, 1)
    assert {:ok, %{"text" => "no worktrees"}} = wt(ctx, %{"op" => "list"})
  end

  @tag timeout: 300_000
  test "create, commit, diff, land: main moves, the release checkout does not, and the worktree is removed", %{
    ctx: ctx,
    repo: repo,
    root: root
  } do
    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "create", "name" => "fix1"})
    assert t =~ "Worktree fix1 created at #{Path.join([repo, "dev", "worktrees", "fix1"])} (repo #{repo})"
    path = Path.join([repo, "dev", "worktrees", "fix1"])
    assert git!(path, ~w(rev-parse --abbrev-ref HEAD)) == "polianka/wt/t1/fix1"
    assert_received {:emit, "worktree.changed", "s1", "created"}
    File.write!(Path.join(path, "b.txt"), "b\n")
    assert {:ok, %{"text" => d}} = wt(ctx, %{"op" => "diff", "name" => "fix1"})
    assert d =~ "1 files, 1 lines" and d =~ "+b"
    git!(repo, ~w(checkout -q --detach))
    assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "fix1", "tests" => "x"})
    assert e =~ "dirty"
    assert {:ok, %{"text" => c}} = wt(ctx, %{"op" => "commit", "name" => "fix1", "message" => "add b"})
    assert c =~ "Committed"
    assert {:error, e2} = wt(ctx, %{"op" => "land", "name" => "fix1"})
    assert e2 =~ "tests_required"
    # main moves meanwhile: land rebases
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "c.txt"), "c\n")
    git!(repo, ~w(add c.txt))
    git!(repo, ~w(commit -q -m c))
    # land moves the branch only (spec rule 1): the release checkout must be detached, and its files stay as they are
    git!(repo, ~w(checkout -q --detach))

    mgr = Ctx.build("m", "t1", repo, "manager", wt_root: root, budget_ms: 120_000)

    assert {:ok, %{"text" => l}} =
             wt(mgr, %{"op" => "land", "name" => "fix1", "tests" => "unit", "check" => "test -f b.txt && test -f c.txt"})

    assert l =~ "Landed fix1 on main"
    assert git!(repo, ~w(log -1 --format=%s main)) == "add b"
    refute File.exists?(Path.join(repo, "b.txt"))
    assert git!(repo, ~w(status --porcelain)) == ""
    refute File.exists?(path)
    assert git!(repo, ~w(branch --list polianka/wt/t1/fix1)) == ""
    assert Worktree.load(ctx) == []
  end

  test "create takes a spare from the pool", %{ctx: ctx, repo: repo, root: root} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo)
    # the spare is the fast path; check it was used, not how long the create took (load makes timing flaky)
    w = Worktree.create(ctx, %{name: "fast", owner: "s1", cwd: repo})
    assert w["from_spare"] == true
    assert [%{"name" => "fast"}] = Worktree.load(ctx)
    assert {:ok, %{"details" => %{"data" => _}}} = wt(ctx, %{"op" => "list"})
    w2 = Worktree.create(ctx, %{name: "fast2", owner: "s1", cwd: repo})
    assert is_boolean(w2["from_spare"])
    assert File.exists?(Path.join(w2["path"], "a.txt"))
  end

  test "land conflict aborts and leaves main untouched", %{ctx: ctx, repo: repo, root: root} do
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => "cf"})
    path = Path.join([repo, "dev", "worktrees", "cf"])
    File.write!(Path.join(path, "a.txt"), "x\n")
    {:ok, _} = wt(ctx, %{"op" => "commit", "name" => "cf", "message" => "x"})
    File.write!(Path.join(repo, "a.txt"), "y\n")
    git!(repo, ~w(commit -qam y))
    head = git!(repo, ~w(rev-parse HEAD))
    git!(repo, ~w(checkout -q --detach))
    assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "cf", "tests" => "t"})
    assert e =~ "conflict" and e =~ "a.txt"
    assert git!(repo, ~w(rev-parse HEAD)) == head
    assert File.exists?(path)
    refute File.exists?(Path.join([root, "dev", ".land.lock"]))
  end

  test "merge main into a worktree, and ownership is enforced", %{ctx: ctx, repo: repo, root: root} do
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => "m1"})
    path = Path.join([repo, "dev", "worktrees", "m1"])
    File.write!(Path.join(path, "w.txt"), "w\n")
    {:ok, _} = wt(ctx, %{"op" => "commit", "name" => "m1", "message" => "w"})
    File.write!(Path.join(repo, "m.txt"), "m\n")
    git!(repo, ~w(add m.txt))
    git!(repo, ~w(commit -q -m m))
    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "merge", "from" => "main", "into" => "m1"})
    assert t =~ "Merged main into m1 (merge)"
    assert File.exists?(Path.join(path, "m.txt"))
    other = Ctx.build("s2", "t1", repo, "build", wt_root: root)
    assert {:error, e} = wt(other, %{"op" => "commit", "name" => "m1"})
    assert e =~ "belongs to s1"
    assert {:error, e2} = wt(other, %{"op" => "merge", "from" => "m1", "into" => "main"})
    assert e2 =~ "into must be one of your worktrees"
  end

  test "remove refuses dirty, then removes", %{ctx: ctx, repo: repo} do
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => "r1"})
    path = Path.join([repo, "dev", "worktrees", "r1"])
    File.write!(Path.join(path, "z"), "z")
    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "remove", "name" => "r1"})
    assert t =~ "uncommitted work"
    File.rm!(Path.join(path, "z"))
    assert {:ok, %{"text" => t2}} = wt(ctx, %{"op" => "remove", "name" => "r1"})
    assert t2 =~ "removed (branch deleted)"
    refute File.exists?(path)
  end

  # the land runs several git steps on NFS under load; the 60 s ExUnit default is too short
  @tag timeout: 180_000
  test "hub_git: manager only, read-only reads, apply/commit/land", %{ctx: ctx, repo: repo, root: root} do
    assert {:error, e} = Tools.call(ctx, "hub_git", %{"op" => "read", "args" => ["log"]})
    assert e =~ "manager"
    # land runs git on NFS under 8-BEAM load; the default 10 s reply budget returns "still running"
    mgr = Ctx.build("m", "t1", repo, "manager", wt_root: root, budget_ms: 120_000)
    assert {:ok, %{"text" => t}} = Tools.call(mgr, "hub_git", %{"op" => "read", "args" => ["log", "--format=%s"]})
    assert t =~ "init"
    assert {:error, e2} = Tools.call(mgr, "hub_git", %{"op" => "read", "args" => ["reset", "--hard"]})
    assert e2 =~ "not read-only"
    assert Worktree.git_not_ro(["branch", "-D", "x"])
    refute Worktree.git_not_ro(["-C", "x", "branch", "--list"])

    for bad <- [
          ["-c", "core.fsmonitor=touch /x", "status"],
          ["-c", "core.pager=sh", "log"],
          ["--git-dir=/x", "log"],
          ["log", "--output=/x"],
          ["diff", "--ext-diff"],
          ["show", "--textconv", "HEAD:a"],
          ["cat-file", "--filters", "HEAD:a"],
          ["grep", "-Ovim", "x"],
          ["diff", "--no-index", "/etc/passwd", "a"],
          ["ls-remote", "--upload-pack=sh", "x"],
          ["config", "--file=/etc/x", "--get", "a"],
          ["help", "log"],
          ["remote", "show", "origin"],
          ["-C", "x", "-c", "a=b", "log"]
        ] do
      assert Worktree.git_not_ro(bad), inspect(bad)
    end

    pwn = Path.join(root, "pwned")

    assert {:error, e4} =
             Tools.call(mgr, "hub_git", %{"op" => "read", "args" => ["-c", "core.fsmonitor=touch #{pwn}", "status"]})

    assert e4 =~ "not read-only"
    refute File.exists?(pwn)
    outside = Path.join(root, "outside")
    File.mkdir_p!(outside)
    assert {:error, e5} = Tools.call(mgr, "hub_git", %{"op" => "read", "args" => ["-C", outside, "log"]})
    assert e5 =~ "outside"
    File.ln_s!(outside, Path.join(repo, "esc"))
    assert {:error, e6} = Tools.call(mgr, "hub_git", %{"op" => "read", "args" => ["-C", Path.join(repo, "esc"), "log"]})
    assert e6 =~ "outside"
    File.rm!(Path.join(repo, "esc"))
    git!(repo, ["config", "core.pager", "touch #{pwn}"])
    assert {:ok, _} = Tools.call(mgr, "hub_git", %{"op" => "read", "args" => ["-C", repo, "diff", "HEAD"]})
    refute File.exists?(pwn)
    git!(repo, ["config", "--unset", "core.pager"])
    {:ok, _} = wt(mgr, %{"op" => "create", "name" => "g1"})
    patch = "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+A\n"
    assert {:ok, %{"text" => a}} = Tools.call(mgr, "hub_git", %{"op" => "apply", "worktree" => "g1", "patch" => patch})
    assert a =~ "Applied to g1"

    assert {:error, e3} =
             Tools.call(mgr, "hub_git", %{"op" => "apply", "worktree" => "g1", "patch" => "--- a/../x\n+++ b/../x\n"})

    assert e3 =~ "outside the worktree"

    assert {:ok, %{"text" => c}} =
             Tools.call(mgr, "hub_git", %{"op" => "commit", "worktree" => "g1", "message" => "cap"})

    assert c =~ "Committed"
    git!(repo, ~w(checkout -q --detach))
    assert {:ok, %{"text" => l}} = Tools.call(mgr, "hub_git", %{"op" => "land", "worktree" => "g1", "tests" => "t"})
    assert l =~ "Landed g1 on main"
    assert git!(repo, ~w(show main:a.txt)) == "A"
    assert File.read!(Path.join(repo, "a.txt")) == "a\n"
  end

  test "merge strategies into a branch via hub_git", %{repo: repo, root: root} do
    mgr = Ctx.build("m", "t1", repo, "manager", wt_root: root, budget_ms: 120_000)
    git!(repo, ~w(branch feat))
    git!(repo, ~w(branch side))
    git!(repo, ~w(checkout -q side))
    File.write!(Path.join(repo, "s.txt"), "s\n")
    git!(repo, ~w(add s.txt))
    git!(repo, ~w(commit -q -m s))
    git!(repo, ~w(checkout -q main))

    assert {:ok, %{"text" => t}} =
             Tools.call(mgr, "hub_git", %{"op" => "merge", "from" => "side", "into" => "feat", "strategy" => "squash"})

    assert t =~ "Merged side into feat (squash)"
    assert git!(repo, ~w(log -1 --format=%s feat)) == "Squash side into feat"
    assert {:ok, %{"text" => n}} = Tools.call(mgr, "hub_git", %{"op" => "merge", "from" => "main", "into" => "feat"})
    assert n =~ "already contains"
    assert {:error, e} = Tools.call(mgr, "hub_git", %{"op" => "merge", "from" => "side", "into" => "main"})
    assert e =~ "tests_required"
    assert File.read!(Path.join([root, "dev", "topics", "t1", "merges.jsonl"])) =~ "squash"
  end

  test "a merge into main runs the land check on the merged result and refuses a lint failure", %{
    repo: repo,
    root: root
  } do
    mgr = Ctx.build("m", "t1", repo, "manager", wt_root: root, budget_ms: 120_000)
    File.mkdir_p!(Path.join(repo, "scripts"))
    gate = Path.join(repo, "scripts/land_check.sh")

    File.write!(
      gate,
      "#!/bin/sh\nif grep -rq LINT_ERROR lib 2>/dev/null; then echo 'lint: LINT_ERROR in lib'; exit 1; fi\necho 'lint ok'\n"
    )

    File.chmod!(gate, 0o755)
    git!(repo, ~w(add scripts/land_check.sh))
    git!(repo, ~w(commit -q -m gate))
    before = git!(repo, ~w(rev-parse main))

    git!(repo, ~w(checkout -q -b bad))
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/bad.ex"), "LINT_ERROR\n")
    git!(repo, ~w(add lib/bad.ex))
    git!(repo, ~w(commit -q -m bad))
    git!(repo, ~w(checkout -q main))

    assert {:error, e} =
             Tools.call(mgr, "hub_git", %{"op" => "merge", "from" => "bad", "into" => "main", "tests" => "ran it"})

    assert e =~ "lint: LINT_ERROR in lib"
    assert e =~ "main was not changed"
    assert git!(repo, ~w(rev-parse main)) == before

    git!(repo, ~w(checkout -q -b good main))
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/good.ex"), "ok\n")
    git!(repo, ~w(add lib/good.ex))
    git!(repo, ~w(commit -q -m good))
    git!(repo, ~w(checkout -q main))

    assert {:ok, %{"text" => t}} =
             Tools.call(mgr, "hub_git", %{"op" => "merge", "from" => "good", "into" => "main", "tests" => "ran it"})

    assert t =~ "Merged good into main"
    assert t =~ "the land check (lint and the affected tests) passed"
    assert git!(repo, ~w(rev-parse main)) != before
  end

  test "build outputs of a tree go to node-local disk and survive its removal", %{ctx: ctx, repo: repo, root: root} do
    System.put_env("PE_BUILD_LOCAL", Path.join(root, "nvme/elixir"))
    on_exit(fn -> System.delete_env("PE_BUILD_LOCAL") end)
    File.write!(Path.join(repo, "mix.exs"), "x\n")
    File.write!(Path.join(repo, "Cargo.toml"), "x\n")
    git!(repo, ~w(add mix.exs Cargo.toml))
    git!(repo, ~w(commit -q -m build-files))
    assert {:ok, %{"text" => _}} = wt(ctx, %{"op" => "create", "name" => "b1"})
    path = Path.join([repo, "dev", "worktrees", "b1"])
    trees = Path.join([root, "nvme", "trees", "repo", "t1", "b1"])

    for dir <- ~w(_build target) do
      assert File.read_link!(Path.join(path, dir)) == Path.join(trees, dir)
      assert File.dir?(Path.join(trees, dir))
    end

    assert git!(path, ~w(status --porcelain)) == ""
    File.write!(Path.join([trees, "_build", "marker"]), "m")
    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "remove", "name" => "b1"})
    assert t =~ "removed"
    refute File.exists?(path)
    assert File.read!(Path.join([trees, "_build", "marker"])) == "m"
  end

  test "B182: a branch merged into main is deleted with its tree even when the checkout sits on another branch",
       %{ctx: ctx, repo: repo} do
    assert {:ok, %{"text" => _}} = wt(ctx, %{"op" => "create", "name" => "m1"})
    path = Path.join([repo, "dev", "worktrees", "m1"])
    branch = path |> git!(~w(rev-parse --abbrev-ref HEAD)) |> String.trim()
    File.write!(Path.join(path, "m1.txt"), "m\n")
    git!(path, ~w(add m1.txt))
    git!(path, ~w(commit -q -m m1))
    tip = path |> git!(~w(rev-parse HEAD)) |> String.trim()
    git!(repo, ~w(checkout -q -b elsewhere))
    git!(repo, ["branch", "-f", "main", tip])
    assert {:ok, %{"text" => _}} = wt(ctx, %{"op" => "remove", "name" => "m1"})
    refute git!(repo, ["branch", "--list", branch]) =~ branch
  end

  test "PE_BUILD_LOCAL=off keeps the tree without build links", %{ctx: ctx, repo: repo} do
    System.put_env("PE_BUILD_LOCAL", "off")
    on_exit(fn -> System.delete_env("PE_BUILD_LOCAL") end)
    File.write!(Path.join(repo, "mix.exs"), "x\n")
    git!(repo, ~w(add mix.exs))
    git!(repo, ~w(commit -q -m mix))
    assert {:ok, %{"text" => _}} = wt(ctx, %{"op" => "create", "name" => "b2"})
    path = Path.join([repo, "dev", "worktrees", "b2"])
    assert {:error, _} = File.lstat(Path.join(path, "_build"))
  end
end
