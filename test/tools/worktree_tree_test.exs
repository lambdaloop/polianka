defmodule Polianka.Tools.WorktreeTreeTest do
  @moduledoc "A tree's owner line, its base, and a refused branch name (rethink part C)."
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees
  alias Polianka.Worktrees.Git

  setup do
    root = Path.join(System.tmp_dir!(), "wtc_#{System.unique_integer([:positive])}") |> Path.expand()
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
    # create runs git on NFS under 8-BEAM load; the 10 s default replies "still running" before the tree exists
    ctx = Ctx.build("s1", "t1", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, root: root, repo: repo, ctx: ctx}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  test "create writes the owner line into the tree's admin dir", %{ctx: ctx, repo: repo} do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "own1"})
    path = Path.join([repo, "dev", "worktrees", "own1"])
    assert Git.owner(path) == "s1"
    gd = git!(path, ~w(rev-parse --absolute-git-dir))
    body = File.read!(Path.join(gd, "polianka-owner"))
    assert body =~ "session s1"
    assert body =~ "topic t1"
  end

  test "create bases a new tree on the main tip", %{ctx: ctx, repo: repo} do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "base1"})
    path = Path.join([repo, "dev", "worktrees", "base1"])
    assert git!(path, ~w(rev-parse HEAD)) == git!(repo, ~w(rev-parse refs/heads/main))
  end

  test "create reattaches a branch that has no tree on disk, at its own tip", %{ctx: ctx, repo: repo} do
    git!(repo, ~w(branch polianka/wt/t1/taken))
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "taken"})
    path = Path.join([repo, "dev", "worktrees", "taken"])
    assert git!(path, ~w(rev-parse --abbrev-ref HEAD)) == "polianka/wt/t1/taken"
    assert git!(path, ~w(rev-parse HEAD)) == git!(repo, ~w(rev-parse refs/heads/polianka/wt/t1/taken))
  end
end
