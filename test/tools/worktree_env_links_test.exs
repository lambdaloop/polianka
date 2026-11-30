defmodule Polianka.Tools.WorktreeEnvLinksTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000
  alias Polianka.Config
  alias Polianka.Tools.Worktree

  @moduletag :tmp_dir

  setup %{tmp_dir: d} do
    repo = Path.join(d, "repo")
    tree = Path.join(d, "tree")
    File.mkdir_p!(Path.join(repo, "vendor/x"))
    File.mkdir_p!(Path.join(repo, "node_modules"))
    File.mkdir_p!(tree)
    {:ok, repo: repo, tree: tree}
  end

  test "the shipped dependency dirs are linked", %{repo: repo, tree: tree} do
    assert Worktree.link_deps(repo, tree) == ["node_modules"]
    assert {:ok, _} = File.read_link(Path.join(tree, "node_modules"))
  end

  test "the repo's env_links config adds more, absolute and escaping entries are refused", %{repo: repo, tree: tree} do
    Config.put_test(:repos, %{repo => %{"env_links" => ["vendor", "/etc", "../x", 5]}})
    assert Worktree.link_deps(repo, tree) == ["node_modules", "vendor"]
    assert File.read_link!(Path.join(tree, "vendor")) == Path.join(repo, "vendor")
    refute File.exists?(Path.join(tree, "etc"))
  end

  test "a path already present in the tree is left alone", %{repo: repo, tree: tree} do
    File.mkdir_p!(Path.join(tree, "vendor"))
    Config.put_test(:repos, %{repo => %{"env_links" => ["vendor"]}})
    assert Worktree.link_deps(repo, tree) == ["node_modules"]
  end
end
