defmodule Polianka.Tools.WorktreeLandTest do
  @moduledoc """
  land moves the main branch with update-ref under the land lock and never touches the release checkout
  (rethink part B, spec rule 1). Covers the refusal while the release checkout is on main, two lands racing,
  adopt copying uncommitted work out of the release checkout, and the main branch read from git config.
  """
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wtl_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    on_exit(fn -> File.rm_rf(root) end)
    # create and land run git on NFS under 8-BEAM load; the 10 s default replies "still running"
    ctx = Ctx.build("s1", "t1", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, root: root, repo: repo, ctx: ctx}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  defp tree_path(repo, name), do: Path.join([repo, "dev", "worktrees", name])

  defp tree_commit(ctx, repo, name, file, body) do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => name})
    path = tree_path(repo, name)
    File.write!(Path.join(path, file), body)
    git!(path, ["add", file])
    git!(path, ["commit", "-q", "-m", "add #{file}"])
    path
  end

  test "land refuses while the release checkout is on main, and moves nothing", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "rb1", "x.txt", "x\n")
    before = git!(repo, ~w(rev-parse refs/heads/main))

    assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "rb1", "tests" => "t", "check" => "true"})
    assert e =~ "is on branch main"
    assert git!(repo, ~w(rev-parse refs/heads/main)) == before
    assert git!(repo, ~w(rev-parse --abbrev-ref HEAD)) == "main"
  end

  test "land refuses when the release checkout switches to main during the check, and moves nothing",
       %{ctx: ctx, repo: repo} do
    git!(repo, ~w(checkout -q --detach))
    tree_commit(ctx, repo, "rb2", "x.txt", "x\n")
    before = git!(repo, ~w(rev-parse refs/heads/main))
    # the check runs after the first on-branch guard passed; it puts the release checkout on main
    check = "git -C #{repo} checkout -q main"

    assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "rb2", "tests" => "t", "check" => check})
    assert e =~ "is on branch main"
    assert git!(repo, ~w(rev-parse refs/heads/main)) == before
    assert git!(repo, ~w(status --porcelain --untracked-files=no)) == ""
  end

  test "two lands racing both land: each rebases on the main the other left", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "ra", "x.txt", "x\n")
    tree_commit(ctx, repo, "rb", "y.txt", "y\n")
    git!(repo, ~w(checkout -q --detach))

    run = fn name ->
      Task.async(fn -> wt(ctx, %{"op" => "land", "name" => name, "tests" => "unit", "check" => "true"}) end)
    end

    results = [run.("ra"), run.("rb")] |> Enum.map(&Task.await(&1, 120_000))
    assert [{:ok, _}, {:ok, _}] = results
    subjects = git!(repo, ~w(log --format=%s main))
    assert subjects =~ "add x.txt"
    assert subjects =~ "add y.txt"
    assert git!(repo, ~w(status --porcelain)) == ""
    refute File.exists?(Path.join(repo, "x.txt"))
  end

  @tag timeout: 600_000
  test "ten sequential lands leave the release checkout clean after every land", %{ctx: ctx, repo: repo} do
    git!(repo, ~w(checkout -q --detach))

    for i <- 1..10 do
      name = "seq#{i}"
      tree_commit(ctx, repo, name, "f#{i}.txt", "#{i}\n")
      assert {:ok, _} = wt(ctx, %{"op" => "land", "name" => name, "tests" => "unit", "check" => "true"})
      assert git!(repo, ~w(status --porcelain --untracked-files=no)) == "", "dirty after land #{i}"
    end

    assert git!(repo, ~w(rev-list --count main)) == "11"
    assert git!(repo, ["status", "--porcelain", "--", ".", ":(exclude)dev/worktrees"]) == ""
  end

  test "adopt copies the uncommitted diff and untracked source into a new tree, and leaves the release checkout alone",
       %{ctx: ctx, repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/u.ex"), "defmodule U do\nend\n")
    File.mkdir_p!(Path.join(repo, "dev"))
    File.write!(Path.join(repo, "dev/note.txt"), "scratch\n")
    # the tree itself appears as untracked under dev/worktrees; the rest of the release status must not change
    status = fn ->
      git!(repo, ["status", "--porcelain", "--untracked-files=all", "--", ".", ":(exclude)dev/worktrees"])
    end

    status_before = status.()
    head_before = git!(repo, ~w(rev-parse HEAD))

    assert {:ok, res} = wt(ctx, %{"op" => "adopt", "name" => "ad1", "cwd" => repo})
    assert res["text"] =~ "tracked diff applied"
    assert res["text"] =~ "1 untracked file copied"

    path = tree_path(repo, "ad1")
    assert File.read!(Path.join(path, "a.txt")) == "changed\n"
    assert File.read!(Path.join(path, "lib/u.ex")) == "defmodule U do\nend\n"
    refute File.exists?(Path.join(path, "dev/note.txt"))
    assert git!(path, ~w(rev-parse HEAD)) == head_before

    assert git!(repo, ~w(rev-parse HEAD)) == head_before
    assert File.read!(Path.join(repo, "a.txt")) == "changed\n"
    assert status.() == status_before
  end

  test "the land target is the main branch from git config, not the checked-out one", %{ctx: ctx, repo: repo} do
    git!(repo, ~w(branch side))
    git!(repo, ~w(config polianka.main side))
    File.write!(Path.join(repo, "c.txt"), "c\n")
    git!(repo, ~w(add c.txt))
    git!(repo, ~w(commit -q -m c))

    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "cfg1"})
    path = tree_path(repo, "cfg1")
    assert git!(path, ~w(rev-parse HEAD)) == git!(repo, ~w(rev-parse refs/heads/side))
  end

  describe "the repo's own land check" do
    test "git config polianka.landcheck runs when the caller passes no check, and a failure blocks the land",
         %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      marker = Path.join(root, "ran")
      git!(repo, ["config", "polianka.landcheck", "echo ran > #{marker}; exit 3"])
      tree_commit(ctx, repo, "lc1", "x.txt", "x\n")
      before = git!(repo, ~w(rev-parse refs/heads/main))

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "lc1"})
      assert e =~ "failed" and e =~ "exit 3"
      assert File.read!(marker) == "ran\n"
      assert git!(repo, ~w(rev-parse refs/heads/main)) == before

      git!(repo, ["config", "polianka.landcheck", "echo ran > #{marker}"])
      File.rm!(marker)
      assert {:ok, r} = wt(ctx, %{"op" => "land", "name" => "lc1"})
      assert is_binary(r) or is_map(r)
      assert File.exists?(marker)
    end

    test "the :repos config land_check wins over git config", %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      marker = Path.join(root, "cfg_ran")
      git!(repo, ["config", "polianka.landcheck", "exit 9"])
      Application.put_env(:polianka, :repos, %{repo => %{"land_check" => "echo cfg > #{marker}"}})
      on_exit(fn -> Application.delete_env(:polianka, :repos) end)
      tree_commit(ctx, repo, "lc3", "y.txt", "y\n")

      assert {:ok, _} = wt(ctx, %{"op" => "land", "name" => "lc3"})
      assert File.read!(marker) == "cfg\n"
    end

    test "a tree with scripts/land_check.sh lands through it", %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      marker = Path.join(root, "script-ran")
      assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "lc2"})
      path = tree_path(repo, "lc2")
      File.mkdir_p!(Path.join(path, "scripts"))
      File.write!(Path.join(path, "scripts/land_check.sh"), "#!/bin/sh\ntouch #{marker}\n")
      File.chmod!(Path.join(path, "scripts/land_check.sh"), 0o755)
      git!(path, ~w(add scripts))
      git!(path, ~w(commit -q -m script))

      assert {:ok, _} = wt(ctx, %{"op" => "land", "name" => "lc2"})
      assert File.exists?(marker)
    end

    test "no check configured and no tests named still refuses", %{ctx: ctx, repo: repo} do
      git!(repo, ~w(checkout -q --detach))
      tree_commit(ctx, repo, "lc3", "x.txt", "x\n")
      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "lc3"})
      assert e =~ "say what you ran"
    end
  end
end
