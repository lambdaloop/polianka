defmodule Polianka.Worktrees.BorrowedGitTest do
  # a home folder whose .git is a symlink to a dotfiles checkout: a topic folder under it is no repo for the hub's
  # git tools (before, hub_git in such a folder read the dotfiles repo)
  use ExUnit.Case, async: true

  alias Polianka.Tools.Files.Store
  alias Polianka.Tools.Worktree.GitTool
  alias Polianka.Tools.Worktree.Trees

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    dots = Path.join(home, "dotfiles")
    project = Path.join(home, "projects/tailcycle")
    real = Path.join(home, "projects/real")
    File.mkdir_p!(project)
    File.mkdir_p!(real)
    File.mkdir_p!(dots)
    git!(dots, ~w(init -q -b main))
    git!(dots, ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m dots))
    File.ln_s!(Path.join(dots, ".git"), Path.join(home, ".git"))
    git!(real, ~w(init -q -b main))
    %{project: project, real: real}
  end

  test "a folder under a borrowed .git has no main checkout", %{project: project} do
    assert Trees.main_checkout(project) == nil
    assert Store.toplevel(project) == nil
  end

  test "a project repo of its own still resolves", %{real: real} do
    assert Trees.real(Trees.main_checkout(real)) == Trees.real(real)
  end

  test "hub_git read refuses the folder instead of reading the dotfiles repo", %{project: project} do
    err =
      assert_raise Polianka.Tools.Worktree.Fail, fn -> GitTool.git_read(%{cwd: project, wt_root: project}, ["log"]) end

    assert err.code == "not_a_git_repo"
  end

  defp git!(dir, args), do: {_, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_DIR", nil}])
end
