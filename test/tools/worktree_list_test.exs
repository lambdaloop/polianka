defmodule Polianka.Tools.WorktreeListTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}
  alias Polianka.Worktrees.Git, as: WtGit
  alias Polianka.Worktrees.Snapshot

  setup do
    base = Path.join(System.tmp_dir!(), "wtl_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(base, "repo")
    File.mkdir_p!(repo)

    for a <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)],
        do: {_, 0} = System.cmd("git", a, cd: repo)

    File.write!(Path.join(repo, "a.txt"), "a\n")
    {_, 0} = System.cmd("git", ~w(add -A), cd: repo)
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: repo)
    prev = Application.get_env(:polianka, :data_dir)
    Polianka.Config.put_test(:data_dir, Path.join(base, "data"))
    start_supervised!(Polianka.Worktrees)

    on_exit(fn ->
      if prev, do: Polianka.Config.put_test(:data_dir, prev), else: Polianka.Config.delete_test(:data_dir)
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

  test "list_timed returns the same rows as list, with a timing for each phase", %{ctx: ctx} do
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "tm1"})

    {rows, timing} = Polianka.Tools.Worktree.Changes.list_timed(ctx)
    assert Enum.map(rows, & &1["name"]) == ["tm1"]
    assert Enum.map(Worktree.list(ctx), & &1["name"]) == ["tm1"]

    for key <- ~w(total_ms known_repos_ms scan_ms stat_ms merge_ms) do
      assert is_integer(timing[key]) and timing[key] >= 0, "missing timing #{key}: #{inspect(timing)}"
    end

    assert timing["owned"] == 1
    assert [_ | _] = timing["repos"]
  end

  test "list serves a stored snapshot from memory, with no git read in the caller", %{ctx: ctx} do
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "st1"})

    {rows, timing} = Polianka.Tools.Worktree.Changes.list_timed(ctx)
    assert [%{"source" => "stored"}] = timing["repos"]
    assert Enum.map(rows, & &1["name"]) == ["st1"]
  end

  test "a repo with no stored snapshot is read in the background, and the list answers within its budget", %{ctx: ctx} do
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "bg1"})
    [repo] = Polianka.Tools.Worktree.Trees.known_repos(ctx)
    Snapshot.drop(repo)

    {elapsed_us, {rows, timing}} = :timer.tc(fn -> Polianka.Tools.Worktree.Changes.list_timed(ctx) end)
    assert [%{"source" => source}] = timing["repos"]
    assert source in ["read", "pending"], inspect(timing)
    assert elapsed_us < 9_000_000, "list took #{div(elapsed_us, 1000)} ms"
    if source == "read", do: assert(Enum.map(rows, & &1["name"]) == ["bg1"])

    # the background read stores its snapshot, so the next list is served from memory
    Polianka.TestWait.until(fn -> Snapshot.get(repo) != nil end, 60_000)
    {rows2, timing2} = Polianka.Tools.Worktree.Changes.list_timed(ctx)
    assert [%{"source" => "stored"}] = timing2["repos"]
    assert Enum.map(rows2, & &1["name"]) == ["bg1"]
  end

  test "state: in_use, landed, stray, and a tree without an owner line is old_layout", %{ctx: ctx, repo: repo} do
    for n <- ~w(a b c), do: assert({:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => n}))
    # the test changes git behind the hub's back, so each read drops the stored snapshot first
    rows = fn ->
      Snapshot.drop(repo)
      Map.new(Worktree.list(ctx), &{&1["name"], &1})
    end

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
    admin = Path.join([repo, ".git", "worktrees", Path.basename(ob["path"])])
    File.rm!(Path.join(admin, "polianka-owner"))
    File.rm!(Polianka.Worktrees.Git.record_path(admin))
    assert rows.()["b"]["state"] == "old_layout"

    assert rows.()["c"]["state"] == "stray"
  end

  test "trees on pe/ branches under var/worktrees are listed read-only as old_layout, never stray", %{
    ctx: ctx,
    repo: repo
  } do
    path = Path.join([repo, "var", "worktrees", "sess9"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "pe/sess9", path], cd: repo)

    # every topic sees the first-layout tree, and it carries no owner
    for c <- [ctx, %{ctx | topic: "t_other"}] do
      row = Enum.find(Worktree.list(c), &(&1["name"] == "sess9"))
      assert row["state"] == "old_layout"
      assert row["owner"] == nil
      assert row["branch"] == "pe/sess9"
      assert row["present"] == true
    end

    # a polianka/wt tree of the topic still lists beside it, and listing changes nothing in git
    mktree(repo, "t_list", "n1")
    Snapshot.drop(repo)
    before = System.cmd("git", ~w(worktree list --porcelain), cd: repo, env: []) |> elem(0)
    assert Enum.sort(Enum.map(Worktree.list(ctx), & &1["name"])) == ["n1", "sess9"]
    assert System.cmd("git", ~w(worktree list --porcelain), cd: repo, env: []) |> elem(0) == before
    assert File.dir?(path)

    {text, _} = hub_list_text(ctx)
    assert text =~ "sess9 [] pe/sess9 owner - · old_layout"
  end

  defp hub_list_text(ctx) do
    {:ok, %{"text" => t, "details" => %{"data" => d}}} = Polianka.Tools.call(ctx, "hub_worktree", %{"op" => "list"})
    {t, d}
  end

  # trees made with plain git plus an owner line: fast, no create op
  defp mktree(repo, topic, name, owner \\ "s1") do
    path = Path.join([repo, "dev", "worktrees", name])

    {_, 0} =
      System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/#{topic}/#{name}", path, "HEAD"],
        cd: repo,
        env: []
      )

    WtGit.write_owner(path, owner, topic)
    # plain git bypasses the hub's own refresh: drop the stored snapshot as a create would
    Snapshot.drop(repo)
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

  test "no polianka.main and no origin/HEAD: the local main is the main, so a merged tree is landed", %{
    ctx: ctx,
    repo: repo
  } do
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

  test "a worktrees.json file is ignored: a tree without an owner line has no owner", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "old"])

    {_, 0} =
      System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/t_list/old", path, "HEAD"], cd: repo, env: [])

    file = Path.join([Worktree.root(ctx), "dev", "topics", "t_list", "worktrees.json"])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, JSON.encode!(%{"worktrees" => [%{"name" => "old", "path" => path, "owner" => "s9"}]}))
    assert [%{"owner" => nil}] = Worktree.load(ctx)
    refute WtGit.owner_info(path)["session"]
  end

  # wall-clock thresholds flake under load, so the property is counted instead: list answers from the
  # trees cache and its cost does not grow with the number of trees (no git per tree)
  @tag timeout: 300_000
  test "list stays cheap on a fixture repo with many trees: git calls per list do not scale with the trees", %{
    ctx: ctx,
    repo: repo
  } do
    for i <- 1..30, do: mktree(repo, "t_list", "f#{i}")
    :ok = Polianka.Worktrees.refresh_trees(repo)
    assert Polianka.Worktrees.status(repo)
    :ok = Polianka.Worktrees.refresh_trees(repo)
    me = self()
    id = "wtl-git-count-#{System.unique_integer([:positive])}"
    :telemetry.attach(id, [:polianka, :git], fn _, _, meta, _ -> send(me, {:git_call, meta.cmd}) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)

    for _ <- 1..5, do: 30 = length(Worktree.list(ctx))
    :telemetry.detach(id)
    {:messages, msgs} = Process.info(self(), :messages)
    calls = for {:git_call, c} <- msgs, do: c
    # the dirty flag costs one ls-files per tree whenever its TTL cache expires (that is the per-tree part,
    # time dependent); everything else is a few repo-wide reads per list, never a call per tree
    repo_wide = Enum.reject(calls, &(&1 == "ls-files"))

    assert length(repo_wide) <= 5 * 8,
           "list ran #{length(repo_wide)} repo-wide git calls in 5 lists: #{inspect(repo_wide)}"
  end

  @tag :bench
  @tag timeout: 300_000
  test "p95 of list on a 30-tree fixture stays bounded (generous wall-clock cap, the git-call count test is the real gate)",
       %{ctx: ctx, repo: repo} do
    for i <- 1..30, do: mktree(repo, "t_list", "f#{i}")
    :ok = Polianka.Worktrees.refresh_trees(repo)
    30 = length(Worktree.list(ctx))

    ms =
      for _ <- 1..20 do
        {us, rows} = :timer.tc(fn -> Worktree.list(ctx) end)
        30 = length(rows)
        us / 1000
      end

    p95 = ms |> Enum.sort() |> Enum.at(ceil(0.95 * length(ms)) - 1)

    IO.puts(
      "hub_worktree list, 30 trees, 20 runs: p95 #{Float.round(p95, 1)} ms, max #{Float.round(Enum.max(ms), 1)} ms"
    )

    assert p95 < 3_000
  end
end
