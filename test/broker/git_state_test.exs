defmodule Polianka.Broker.GitStateTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.GitState

  @moduletag :tmp_dir

  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@example.org"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@example.org"}
  ]

  defp git(dir, args), do: System.cmd("git", args, cd: dir, env: @env, stderr_to_stdout: true) |> elem(0)

  setup ctx do
    origin = Path.join(ctx.tmp_dir, "origin.git")
    File.mkdir_p!(origin)
    git(origin, ["init", "-q", "--bare", "-b", "main"])
    repo = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "repo") |> tap(&File.mkdir_p!/1))
    git(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "a"), "1")
    git(repo, ["add", "."])
    git(repo, ["commit", "-q", "-m", "one"])
    git(repo, ["remote", "add", "origin", origin])
    git(repo, ["push", "-q", "origin", "main"])
    %{repo: repo}
  end

  test "a clean pushed repo is not at risk", %{repo: repo} do
    state = GitState.of(repo)
    assert state == %{"repo" => repo, "dirty" => 0, "unpushed" => 0}
    refute GitState.at_risk?(state)
  end

  test "an edited file and an untracked one count as uncommitted", %{repo: repo} do
    File.write!(Path.join(repo, "a"), "2")
    File.write!(Path.join(repo, "new"), "x")
    assert %{"dirty" => 2} = state = GitState.of(repo)
    assert GitState.at_risk?(state)
  end

  test "a commit on no remote counts as unpushed", %{repo: repo} do
    File.write!(Path.join(repo, "a"), "2")
    git(repo, ["commit", "-q", "-am", "two"])
    assert %{"dirty" => 0, "unpushed" => 1} = state = GitState.of(repo)
    assert GitState.at_risk?(state)
  end

  test "a path outside any repo has no git state", ctx do
    plain = Path.join(ctx.tmp_dir, "plain")
    File.mkdir_p!(plain)
    assert GitState.of(plain, fn _dir, _args -> {:error, :not_a_repo} end) == nil
    refute GitState.at_risk?(nil)
  end

  test "an unreadable answer counts as at risk, never as clean", %{repo: repo} do
    runner = fn
      _dir, ["rev-parse" | _] -> {:ok, repo <> "\n"}
      _dir, _args -> {:error, :timeout}
    end

    assert GitState.at_risk?(GitState.of(repo, runner))
  end
end
