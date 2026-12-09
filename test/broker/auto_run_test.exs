defmodule Polianka.Broker.AutoRunTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Polianka.Broker.AutoRun

  @branch "polianka/wt/t1/w1"
  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@example.com"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@example.com"}
  ]

  setup %{tmp_dir: tmp} do
    main = Path.join(tmp, "main")
    wt = Path.join(tmp, "wts/w1")
    File.mkdir_p!(main)
    git!(main, ["init", "-q", "-b", "main"])
    File.write!(Path.join(main, "a.txt"), "a\n")
    git!(main, ["add", "a.txt"])
    git!(main, ["commit", "-q", "-m", "init"])
    git!(main, ["worktree", "add", "-q", "-b", @branch, wt])
    File.write!(Path.join(wt, "b.txt"), "b\n")
    git!(wt, ["add", "b.txt"])
    git!(wt, ["commit", "-q", "-m", "b"])
    commit = git!(wt, ["rev-parse", "HEAD"])
    stamp(wt, commit, "PASS")
    %{main: main, wt: wt, commit: commit}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-c", "commit.gpgsign=false", "-C", dir | args], stderr_to_stdout: true, env: @env)
    String.trim(out)
  end

  defp stamp(wt, commit, result) do
    File.mkdir_p!(Path.join(wt, "tmp"))
    File.write!(Path.join(wt, "tmp/gate-stamp.json"), Jason.encode!(%{"commit" => commit, "result" => result}))
  end

  defp mine(_tree), do: %{"session" => "s1", "topic" => "t"}
  defp other(_tree), do: %{"session" => "s2"}
  defp none(_tree), do: nil

  defp req(cwd, argv, extra \\ %{}) do
    Map.merge(%{"argv" => argv, "cwd" => cwd, "paths" => [], "class" => nil}, extra)
  end

  defp bound(r, owner \\ &mine/1), do: AutoRun.bound(r, "s1", owner: owner)

  test "fast-forwarding the own branch into main after a passing gate runs with no card", %{main: main} do
    assert bound(req(main, ["git", "merge", "--ff-only", @branch])) == "own_merge"
    assert bound(req(main, ["git", "-C", main, "merge", "--ff-only", @branch])) == "own_merge"
  end

  test "the class the broker reads from a plain git merge (jobs) is eligible", %{main: main} do
    assert bound(req(main, ["git", "merge", "--ff-only", @branch], %{"class" => "jobs"})) == "own_merge"
    assert bound(req(main, ["git", "merge", "--ff-only", @branch], %{"class" => "publish"})) == nil
  end

  test "no card is skipped without a PASS stamp for the branch tip", %{main: main, wt: wt, commit: commit} do
    argv = ["git", "merge", "--ff-only", @branch]
    File.rm!(Path.join(wt, "tmp/gate-stamp.json"))
    assert bound(req(main, argv)) == nil

    stamp(wt, "0000000000000000000000000000000000000000", "PASS")
    assert bound(req(main, argv)) == nil

    stamp(wt, commit, "FAIL")
    assert bound(req(main, argv)) == nil
  end

  test "another session's worktree or no owner never matches", %{main: main} do
    argv = ["git", "merge", "--ff-only", @branch]
    assert bound(req(main, argv), &other/1) == nil
    assert bound(req(main, argv), &none/1) == nil
  end

  test "the cwd must be the main checkout, not the worktree", %{wt: wt} do
    assert bound(req(wt, ["git", "merge", "--ff-only", @branch])) == nil
    assert bound(req(wt, ["git", "-C", wt, "merge", "--ff-only", @branch])) == nil
  end

  test "only fast-forward merges of polianka/wt branches match", %{main: main} do
    for argv <- [
          ["git", "merge", @branch],
          ["git", "merge", "--no-ff", @branch],
          ["git", "merge", "--ff-only", "main"],
          ["git", "merge", "--ff-only", @branch, "--force"],
          ["git", "push", "origin", @branch],
          ["git", "pull", "--ff-only", @branch],
          ["sh", "-c", "git merge --ff-only #{@branch}"]
        ] do
      assert bound(req(main, argv)) == nil, inspect(argv)
    end
  end

  test "a request with a class or any path never matches", %{main: main, wt: wt} do
    argv = ["git", "merge", "--ff-only", @branch]
    assert bound(req(main, argv, %{"class" => "publish"})) == nil
    assert bound(req(main, argv, %{"class" => "data_delete"})) == nil
    assert bound(req(main, argv, %{"paths" => [wt]})) == nil
  end

  test "a branch checked out in no worktree never matches", %{main: main} do
    git!(main, ["branch", "polianka/wt/t1/w2"])
    assert bound(req(main, ["git", "merge", "--ff-only", "polianka/wt/t1/w2"])) == nil
  end

  test "mark records the approver, the decision and the bound name on the broker record" do
    rec = AutoRun.mark(%{"id" => "r1"}, "own_merge")
    assert rec == %{"id" => "r1", "approver" => "auto: own_merge", "decided" => "auto_bounded", "bound" => "own_merge"}
  end
end
