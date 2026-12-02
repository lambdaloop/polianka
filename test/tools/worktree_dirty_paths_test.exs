defmodule Polianka.Tools.WorktreeDirtyPathsTest do
  @moduledoc """
  The land overlap check asks git for the uncommitted paths among the landed files only. It returns the same
  entries a full status would, runs no git for an empty list, and matches names with glob characters literally.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 120_000

  alias Polianka.Tools.Worktree.Changes
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wtdp_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    for f <- ["a.txt", "b.txt", "d.txt"], do: File.write!(Path.join(repo, f), "#{f}\n")
    git!(repo, ~w(add a.txt b.txt d.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, repo: repo}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
    String.trim(out)
  end

  test "lists only the asked paths that are dirty, untracked included", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    File.write!(Path.join(repo, "c.txt"), "new\n")
    File.write!(Path.join(repo, "b.txt"), "also changed\n")

    assert Enum.sort(Changes.dirty_paths(repo, ["a.txt", "c.txt"])) == ["a.txt", "c.txt"]
    assert Changes.dirty_paths(repo, ["d.txt"]) == []
    assert Changes.dirty_paths(repo, ["a.txt"]) == ["a.txt"]
  end

  test "an empty list asks git for nothing", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    assert Changes.dirty_paths(repo, []) == []
  end

  test "a name with glob characters matches itself, not a pattern", %{repo: repo} do
    File.write!(Path.join(repo, "x[1].txt"), "bracket\n")
    assert Changes.dirty_paths(repo, ["x[1].txt"]) == ["x[1].txt"]
    assert Changes.dirty_paths(repo, ["x1.txt"]) == []
  end

  test "a landed list longer than one argv still reports its dirty file", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    # 3000 names of 800 bytes is about 2.4 MB of arguments, more than one git call can take
    long = for i <- 1..3000, do: "p#{i}_" <> String.duplicate("x", 790)
    assert Changes.dirty_paths(repo, long ++ ["a.txt"]) == ["a.txt"]
  end
end
