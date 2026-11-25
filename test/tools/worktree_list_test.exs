defmodule Polianka.Tools.WorktreeListTest do
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}

  setup do
    base = Path.join(System.tmp_dir!(), "wtl_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(base, "repo")
    File.mkdir_p!(repo)
    for a <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)], do: {_, 0} = System.cmd("git", a, cd: repo)
    File.write!(Path.join(repo, "a.txt"), "a\n")
    {_, 0} = System.cmd("git", ~w(add -A), cd: repo)
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: repo)
    prev = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, Path.join(base, "data"))
    start_supervised!(Polianka.Worktrees)
    on_exit(fn ->
      if prev, do: Application.put_env(:polianka, :data_dir, prev), else: Application.delete_env(:polianka, :data_dir)
      File.rm_rf(base)
    end)
    # creates run git under 8-BEAM load; the default 10 s reply budget returns "still running" and the list misses the tree
    ctx = Ctx.build("s1", "t_list", repo, "build", wt_root: base, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, ctx: ctx, repo: repo}
  end

  test "list returns one row per tree from git, with present and dirty flags, and none for other topics", %{ctx: ctx} do
    for i <- 1..5 do
      assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "l#{i}"})
    end

    rows = Worktree.list(ctx)
    assert rows |> Enum.map(& &1["name"]) |> Enum.sort() == ["l1", "l2", "l3", "l4", "l5"]
    assert Enum.all?(rows, &(&1["present"] == true and is_boolean(&1["dirty"])))
    assert Enum.all?(rows, &(&1["branch"] == "polianka/wt/t_list/" <> &1["name"]))

    other = %{ctx | topic: "t_other"}
    assert Worktree.list(other) == []
  end

  test "state: in_use, landed, stray, and a tree without an owner line is old_layout", %{ctx: ctx, repo: repo} do
    for n <- ~w(a b c), do: assert({:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => n}))
    rows = fn -> Map.new(Worktree.list(ctx), &{&1["name"], &1}) end
    # a fresh branch sits at main so counts as merged
    assert Enum.all?(Map.values(rows.()), &(&1["state"] == "landed"))

    for n <- ~w(a b c) do
      w = rows.()[n]["path"]
      File.write!(Path.join(w, n <> ".txt"), n)
      {_, 0} = System.cmd("git", ~w(add -A), cd: w, env: [])
      {_, 0} = System.cmd("git", ~w(-c user.email=t@t -c user.name=t commit -q -m x), cd: w, env: [])
    end

    # session s1 is not registered in this test: owner dead, work unlanded
    assert Enum.all?(Map.values(rows.()), &(&1["state"] == "stray"))

    {:ok, _} = Registry.register(Polianka.Registry, {:session, "s1"}, nil)
    assert Enum.all?(Map.values(rows.()), &(&1["state"] == "in_use"))
    Registry.unregister(Polianka.Registry, {:session, "s1"})

    ob = rows.()["b"]
    File.rm!(Path.join([repo, ".git", "worktrees", Path.basename(ob["path"]), "polianka-owner"]))
    assert rows.()["b"]["state"] == "old_layout"

    assert rows.()["c"]["state"] == "stray"
  end

  test "trees on pe/ branches under var/worktrees are listed old_layout, never stray", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "var", "worktrees", "sess9"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "pe/sess9", path], cd: repo)
    row = Enum.find(Worktree.list(ctx), &(&1["name"] == "sess9"))
    assert row["state"] == "old_layout"
    assert row["owner"] == nil
  end

  # trees made with plain git plus an owner line: fast, no create op
  defp mktree(repo, topic, name, owner \\ "s1") do
    path = Path.join([repo, "dev", "worktrees", name])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/#{topic}/#{name}", path, "HEAD"], cd: repo, env: [])
    Polianka.Worktrees.Git.write_owner(path, owner, topic)
    path
  end

  defp rows(ctx), do: Map.new(Worktree.list(ctx), &{&1["name"], &1})

  test "list reads the Repo cache when one runs and git directly when none does", %{ctx: ctx, repo: repo} do
    mktree(repo, "t_list", "c1")
    assert Polianka.Worktrees.cached_trees(repo) == nil
    assert Map.keys(rows(ctx)) == ["c1"]

    # start the Repo and fill its cache: list now answers from it
    assert Polianka.Worktrees.status(repo)
    :ok = Polianka.Worktrees.refresh_trees(repo)
    assert is_list(Polianka.Worktrees.cached_trees(repo))
    assert Map.keys(rows(ctx)) == ["c1"]

    # a tree added behind the cache's back shows once the cache refreshes (the cache
    # may also refresh on its own, so the stale window is not asserted)
    mktree(repo, "t_list", "c2")
    :ok = Polianka.Worktrees.refresh_trees(repo)
    assert Enum.sort(Map.keys(rows(ctx))) == ["c1", "c2"]
  end

  test "no polianka.main and no origin/HEAD: the local main is the main, so a merged tree is landed", %{ctx: ctx, repo: repo} do
    p = mktree(repo, "t_list", "m1")
    mktree(repo, "t_list", "m2")
    File.write!(Path.join(p, "x.txt"), "x")
    {_, 0} = System.cmd("git", ~w(add -A), cd: p, env: [])
    {_, 0} = System.cmd("git", ~w(-c user.email=t@t -c user.name=t commit -q -m x), cd: p, env: [])
    {_, 0} = System.cmd("git", ["merge", "-q", "--ff-only", "polianka/wt/t_list/m1"], cd: repo, env: [])
    r = rows(ctx)
    assert r["m1"]["landed"] == true
    assert r["m2"]["landed"] == true
  end

  test "a repo with no main branch at all lists its trees without crashing, none landed", %{ctx: ctx, repo: repo} do
    {_, 0} = System.cmd("git", ~w(branch -m main trunk), cd: repo, env: [])
    mktree(repo, "t_list", "k1")
    r = rows(ctx)
    assert r["k1"]["landed"] == false
    assert r["k1"]["state"] == "stray"
  end

  test "legacy owner migration runs once: the owner line wins after the first load", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "old"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/t_list/old", path, "HEAD"], cd: repo, env: [])
    file = Path.join([Worktree.root(ctx), "dev", "topics", "t_list", "worktrees.json"])
    File.mkdir_p!(Path.dirname(file))
    entry = fn owner -> %{"name" => "old", "path" => path, "owner" => owner, "purpose" => "fix", "created_at" => "2026-01-01T00:00:00Z"} end
    File.write!(file, JSON.encode!(%{"worktrees" => [entry.("s9")]}))
    assert [%{"owner" => "s9"}] = Worktree.load(ctx)
    File.write!(file, JSON.encode!(%{"worktrees" => [entry.("s10")]}))
    assert [%{"owner" => "s9"}] = Worktree.load(ctx)
  end

  test "list stays fast on a fixture repo with many trees (median of 5 under jcode's 3 s auto-background)", %{ctx: ctx, repo: repo} do
    for i <- 1..30, do: mktree(repo, "t_list", "f#{i}")
    :ok = Polianka.Worktrees.refresh_trees(repo)
    assert Polianka.Worktrees.status(repo)
    :ok = Polianka.Worktrees.refresh_trees(repo)
    ms = for _ <- 1..5, do: (t0 = System.monotonic_time(:millisecond); 30 = length(Worktree.list(ctx)); System.monotonic_time(:millisecond) - t0)
    assert ms |> Enum.sort() |> Enum.at(2) < 1_000
  end
end
