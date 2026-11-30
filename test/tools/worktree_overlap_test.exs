defmodule Polianka.Tools.WorktreeOverlapTest do
  @moduledoc """
  Parts of rethink part E (spec rule 4): a commit warns when another unlanded tree changes the same files, a tree
  based on an unlanded tree says so, a land conflict names the files and the commit that landed first (no
  "-2" advice), and the check runs under the land lock, so one land's gate finishes before the next land starts.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wto_#{System.unique_integer([:positive])}") |> Path.expand()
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
    # land and create run git on NFS under 8-BEAM load; the 10 s default replies "still running"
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

  test "a commit names the files another unlanded tree already changes", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "first", "shared.txt", "one\n")
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "second"})
    File.write!(Path.join(tree_path(repo, "second"), "shared.txt"), "two\n")

    assert {:ok, res} = wt(ctx, %{"op" => "commit", "name" => "second", "message" => "edit shared"})
    assert res["text"] =~ "Also changed in unlanded tree first: shared.txt"
  end

  test "a tree based on an unlanded tree is told to land that tree first", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "first", "first.txt", "f\n")

    assert {:ok, res} =
             wt(ctx, %{"op" => "create", "name" => "second", "base" => "polianka/wt/t1/first"})

    assert res["text"] =~ "Based on unlanded tree first, which changes first.txt"
    assert res["text"] =~ "land that tree first"
    assert File.read!(Path.join(tree_path(repo, "second"), "first.txt")) == "f\n"
  end

  test "a land conflict names the file and the commit that landed first, and keeps the tree", %{ctx: ctx, repo: repo} do
    git!(repo, ~w(checkout -q --detach))
    tree_commit(ctx, repo, "x", "a.txt", "x\n")
    tree_commit(ctx, repo, "y", "a.txt", "y\n")

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "x", "tests" => "unit", "check" => "true"})
    assert {:error, e} = wt(manager(ctx), %{"op" => "land", "name" => "y", "tests" => "unit", "check" => "true"})

    assert e =~ "conflicts in a.txt"
    assert e =~ "The commit that landed first:"
    assert e =~ "add a.txt"
    assert e =~ ~s(op:"merge")
    refute e =~ "-2"
    assert File.dir?(tree_path(repo, "y"))
    assert git!(repo, ~w(status --porcelain --untracked-files=no)) == ""
  end

  test "the check runs under the land lock", %{ctx: ctx, repo: repo, root: root} do
    git!(repo, ~w(checkout -q --detach))
    tree_commit(ctx, repo, "c1", "c.txt", "c\n")
    lock = Path.join([root, "dev", ".land.lock"])

    assert {:ok, _} =
             wt(manager(ctx), %{"op" => "land", "name" => "c1", "tests" => "unit", "check" => "test -d #{lock}"})

    assert git!(repo, ~w(log -1 --format=%s main)) == "add c.txt"
  end

  defp manager(ctx),
    do:
      Ctx.build(ctx.session_id, ctx.topic, ctx.cwd, "manager",
        wt_root: ctx[:wt_root],
        budget_ms: ctx[:budget_ms],
        emit: ctx[:emit]
      )
end
