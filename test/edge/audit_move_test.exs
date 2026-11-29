defmodule Polianka.Edge.AuditMoveTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.RootsExtra
  alias Polianka.Worktrees

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))

    start_supervised!(Worktrees)
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 0, cap: 2, poll_ms: 0, pool_dir: Path.join(dir, "pool"))
    {:ok, repo: repo, dir: dir}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
    String.trim(out)
  end

  test "a missing patch is an error, not a worktree that Lili is told holds her changes", %{repo: repo} do
    assert {:error, :patch_missing} = RootsExtra.audit_move(repo, "no-such.patch", nil)
    assert {:error, :patch_missing} = RootsExtra.audit_move(repo, nil, nil)
  end

  test "a failed move leaves no audit tree behind", %{repo: repo} do
    File.write!(Path.join(repo, "bad.patch"), "this is not a patch\n")
    assert {:error, _} = RootsExtra.audit_move(repo, "bad.patch", nil)
    assert {:error, :patch_missing} = RootsExtra.audit_move(repo, "no-such.patch", nil)
    dir = Path.join([repo, "dev", "worktrees"])
    left = if File.dir?(dir), do: Enum.filter(File.ls!(dir), &String.starts_with?(&1, "audit-")), else: []
    assert left == []
  end

  test "a patch that does not apply is an error", %{repo: repo} do
    File.write!(Path.join(repo, "bad.patch"), "this is not a patch\n")
    assert {:error, _} = RootsExtra.audit_move(repo, "bad.patch", nil)
  end

  test "a good patch is applied and committed on the new branch", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "a\nb\n")
    patch = git!(repo, ~w(diff)) <> "\n"
    git!(repo, ~w(checkout -- a.txt))
    File.write!(Path.join(repo, "ok.patch"), patch)

    assert {:ok, name} = RootsExtra.audit_move(repo, "ok.patch", nil)
    tree = Path.join([repo, "dev", "worktrees", name])
    assert File.read!(Path.join(tree, "a.txt")) == "a\nb\n"
    assert git!(tree, ~w(status --porcelain)) == ""
  end
end
