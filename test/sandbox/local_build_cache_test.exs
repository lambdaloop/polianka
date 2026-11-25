defmodule Polianka.Sandbox.LocalBuildCacheTest do
  # A linked tree's `_build` is a symlink to node-local disk (Polianka.Tools.Worktree.localize_build_dirs/4).
  # The sandbox must grant exactly that dir, or mix cannot write its build in a sandboxed session.
  use ExUnit.Case, async: false

  alias Polianka.Sandbox

  @moduletag :tmp_dir

  setup %{tmp_dir: base} do
    repo = Path.join(base, "repo")
    gd = Path.join(repo, ".git/worktrees/t1")
    File.mkdir_p!(Path.join(repo, ".git/objects"))
    File.mkdir_p!(gd)
    File.write!(Path.join(gd, "HEAD"), "ref: refs/heads/polianka/wt/tp/t1\n")
    File.write!(Path.join(gd, "commondir"), "../..\n")
    tree = Path.join(repo, "dev/worktrees/t1")
    File.mkdir_p!(tree)
    File.write!(Path.join(tree, ".git"), "gitdir: #{gd}\n")

    old = System.get_env("PE_BUILD_LOCAL")
    System.put_env("PE_BUILD_LOCAL", Path.join(base, "local/x"))

    on_exit(fn ->
      if old, do: System.put_env("PE_BUILD_LOCAL", old), else: System.delete_env("PE_BUILD_LOCAL")
    end)

    %{tree: tree, root: Path.join(base, "local/trees"), base: base}
  end

  defp granted(tree) do
    fs = Sandbox.real_fs()
    for c <- Sandbox.build_caches(%{build_caches: ["_build"]}, [tree], fs), do: c.path
  end

  defp link_to(tree, target) do
    File.mkdir_p!(target)
    File.ln_s!(target, Path.join(tree, "_build"))
    Sandbox.real_fs().realpath.(target)
  end

  test "the tree's own node-local _build is granted", %{tree: tree, root: root} do
    real = link_to(tree, Path.join(root, "repo/tp/t1/_build"))
    assert real in granted(tree)
  end

  test "a _build pointing at another topic's tree is not granted", %{tree: tree, root: root} do
    real = link_to(tree, Path.join(root, "repo/other/t1/_build"))
    refute real in granted(tree)
  end

  test "a _build pointing outside the build root is not granted", %{tree: tree, base: base} do
    real = link_to(tree, Path.join(base, "elsewhere/_build"))
    refute real in granted(tree)
  end
end
