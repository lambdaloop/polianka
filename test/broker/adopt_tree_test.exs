defmodule Polianka.Broker.AdoptTreeTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Polianka.Broker.AdoptTree
  alias Polianka.Broker.AutoRun
  alias Polianka.Worktrees.Git

  @branch "polianka/wt/t1/w1"
  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@example.com"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@example.com"}
  ]

  setup %{tmp_dir: tmp} do
    main = Path.join(tmp, "main")
    File.mkdir_p!(main)
    git!(main, ["init", "-q", "-b", "main"])
    File.write!(Path.join(main, "a.txt"), "a\n")
    git!(main, ["add", "a.txt"])
    git!(main, ["commit", "-q", "-m", "init"])
    %{main: main, wt: Path.join(tmp, "wts/w1"), tmp: tmp}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-c", "commit.gpgsign=false", "-C", dir | args], stderr_to_stdout: true, env: @env)
    String.trim(out)
  end

  # what an approved `git worktree add` leaves behind: the tree on its own branch, one commit, a PASS stamp
  defp add_worktree!(main, wt) do
    git!(main, ["worktree", "add", "-q", "-b", @branch, wt, "main"])
    File.write!(Path.join(wt, "b.txt"), "b\n")
    git!(wt, ["add", "b.txt"])
    git!(wt, ["commit", "-q", "-m", "b"])
    commit = git!(wt, ["rev-parse", "HEAD"])
    File.mkdir_p!(Path.join(wt, "tmp"))
    File.write!(Path.join(wt, "tmp/gate-stamp.json"), Jason.encode!(%{"commit" => commit, "result" => "PASS"}))
  end

  defp add_argv(main, wt), do: ["git", "-C", main, "worktree", "add", "-q", "-b", @branch, wt, "main"]

  defp rec(cwd, argv, session \\ "s1") do
    %{"argv" => argv, "cwd" => cwd, "session" => session, "topic" => "t1"}
  end

  defp merge_req(main) do
    Map.merge(rec(main, ["git", "merge", "--ff-only", @branch]), %{"paths" => [], "class" => nil})
  end

  test "the tree an approved worktree add made gets the requesting session's owner line", %{main: main, wt: wt} do
    add_worktree!(main, wt)
    assert Git.owner_info(wt) == nil

    assert :ok = AdoptTree.adopt(rec(main, add_argv(main, wt)))
    assert %{"session" => "s1", "topic" => "t1", "purpose" => _} = Git.owner_info(wt)
  end

  test "a merge of that branch goes from a card to a card-free own merge once the owner line is written",
       %{main: main, wt: wt} do
    add_worktree!(main, wt)
    assert AutoRun.bound(merge_req(main), "s1") == nil

    AdoptTree.adopt(rec(main, add_argv(main, wt)))
    assert AutoRun.bound(merge_req(main), "s1") == "own_merge"
    assert AutoRun.bound(merge_req(main), "s2") == nil
  end

  test "an argv that is not a worktree add, and a tree that is not on disk, write nothing", %{
    main: main,
    wt: wt,
    tmp: tmp
  } do
    add_worktree!(main, wt)
    assert :ok = AdoptTree.adopt(rec(main, ["git", "merge", "--ff-only", @branch]))
    assert Git.owner_info(wt) == nil

    missing = Path.join(tmp, "not-there")
    assert :ok = AdoptTree.adopt(rec(main, ["git", "-C", main, "worktree", "add", missing]))
    refute File.exists?(missing)
  end

  test "a record with no session, and a path that is not a usable worktree, are ignored without raising",
       %{main: main, wt: wt} do
    add_worktree!(main, wt)
    assert :ok = AdoptTree.adopt(%{"argv" => add_argv(main, wt), "cwd" => main})

    broken = Path.join(Path.dirname(wt), "broken")
    File.mkdir_p!(broken)
    File.write!(Path.join(broken, ".git"), "gitdir: /nonexistent/elsewhere\n")
    assert :ok = AdoptTree.adopt(rec(main, ["git", "-C", main, "worktree", "add", broken]))
    assert Git.owner_info(broken) == nil
    assert Git.owner_info(wt) == nil
  end

  test "added_tree reads the new tree's path from the argv forms git accepts" do
    main = "/repo/main"
    wt = "/repo/wts/w1"

    assert AdoptTree.added_tree(["git", "-C", main, "worktree", "add", "-q", "-b", @branch, wt, "main"], "/x") ==
             {:ok, wt}

    assert AdoptTree.added_tree(["git", "worktree", "add", "-B", "b", wt], main) == {:ok, wt}
    assert AdoptTree.added_tree(["git", "worktree", "add", "--detach", wt], main) == {:ok, wt}
    assert AdoptTree.added_tree(["git", "worktree", "add", "../w1"], main) == {:ok, Path.expand("../w1", main)}
    assert AdoptTree.added_tree(["git", "worktree", "list"], main) == :error
    assert AdoptTree.added_tree(["git", "merge", "--ff-only", @branch], main) == :error
    assert AdoptTree.added_tree(["sh", "-c", "git worktree add x"], main) == :error
  end
end
