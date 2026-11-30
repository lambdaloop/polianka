defmodule Polianka.Tools.WorktreeMigrateTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Worktrees.{Git, Migrate}

  setup do
    base = Path.join(System.tmp_dir!(), "wtm_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(base, "repo")
    File.mkdir_p!(repo)

    for a <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)],
        do: {_, 0} = System.cmd("git", a, cd: repo, env: [])

    File.write!(Path.join(repo, "a.txt"), "a\n")
    {_, 0} = System.cmd("git", ~w(add -A), cd: repo, env: [])
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: repo, env: [])
    on_exit(fn -> File.rm_rf(base) end)
    {:ok, repo: repo}
  end

  defp old_tree(repo, sid, work?) do
    path = Path.join([repo, "var", "worktrees", sid])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "pe/" <> sid, path], cd: repo, env: [])

    if work? do
      File.write!(Path.join(path, sid <> ".txt"), sid)
      {_, 0} = System.cmd("git", ~w(add -A), cd: path, env: [])
      {_, 0} = System.cmd("git", ~w(commit -q -m work), cd: path, env: [])
    end

    path
  end

  # main moves on, so a tree whose branch has no commit of its own now counts as landed
  defp advance_main(repo) do
    File.write!(Path.join(repo, "main-#{System.unique_integer([:positive])}.txt"), "m\n")
    {_, 0} = System.cmd("git", ~w(add -A), cd: repo, env: [])
    {_, 0} = System.cmd("git", ~w(commit -q -m advance), cd: repo, env: [])
  end

  test "B221: a fresh tree still at main's tip is moved, not removed as landed", %{repo: repo} do
    fresh = old_tree(repo, "fresh", false)
    steps = Migrate.run(repo, "t1")
    assert [{%{action: :move}, :dry}] = steps
    assert File.dir?(fresh)
  end

  test "dry run changes nothing and names a move for unlanded work and a removal for a landed clean tree", %{repo: repo} do
    keep = old_tree(repo, "keep", true)
    gone = old_tree(repo, "gone", false)
    advance_main(repo)
    steps = Migrate.run(repo, "t1")
    assert Enum.all?(steps, &match?({_, :dry}, &1))
    assert Map.new(steps, fn {s, _} -> {Path.basename(s.path), s.action} end) == %{"keep" => :move, "gone" => :remove}
    assert File.dir?(keep) and File.dir?(gone)
  end

  test "apply moves unlanded work to dev/worktrees on polianka/wt/<topic>/<name> with an owner line, removes the landed tree",
       %{repo: repo} do
    keep = old_tree(repo, "keep", true)
    gone = old_tree(repo, "gone", false)
    advance_main(repo)
    assert [{_, :ok}, {_, :ok}] = Migrate.run(repo, "t1", true)

    to = Path.join([repo, "dev", "worktrees", "keep"])
    assert File.exists?(Path.join(to, "keep.txt"))
    refute File.exists?(keep)
    refute File.exists?(gone)
    assert {:ok, "polianka/wt/t1/keep\n"} = Git.run(to, ["rev-parse", "--abbrev-ref", "HEAD"])
    assert %{"session" => "keep", "topic" => "t1"} = Git.owner_info(to)
    assert {:ok, ""} = Git.run(repo, ["branch", "--list", "pe/gone"])
  end

  test "read once: a second run finds no first-layout tree, so nothing reads the old layout afterwards", %{repo: repo} do
    old_tree(repo, "keep", true)
    assert [_] = Migrate.plan(repo, "t1")
    Migrate.run(repo, "t1", true)
    assert Migrate.plan(repo, "t1") == []
    assert Migrate.run(repo, "t1", true) == []
  end

  test "a target that exists is skipped with its reason and the tree stays", %{repo: repo} do
    keep = old_tree(repo, "keep", true)
    File.mkdir_p!(Path.join([repo, "dev", "worktrees", "keep"]))
    assert [{%{action: :skip, reason: reason}, :ok}] = Migrate.run(repo, "t1", true)
    assert reason =~ "exists"
    assert File.dir?(keep)
  end
end
