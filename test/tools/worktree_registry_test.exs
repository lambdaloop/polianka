defmodule Polianka.Tools.WorktreeRegistryTest do
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}
  alias Polianka.Worktrees.Git

  setup do
    base = Path.join(System.tmp_dir!(), "wtr_#{System.unique_integer([:positive])}") |> Path.expand()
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
    # land runs git on NFS under 8-BEAM load: the 10 s default budget replies "still running"
    ctx = Ctx.build("s1", "t_reg", repo, "build", wt_root: base, emit: fn _, _, _, _ -> :ok end, budget_ms: 120_000)
    {:ok, ctx: ctx, repo: repo, base: base}
  end

  defp names(ctx), do: Worktree.load(ctx) |> Enum.map(& &1["name"]) |> Enum.sort()
  defp legacy_file(ctx), do: Path.join([Worktree.root(ctx), "dev", "topics", "t_reg", "worktrees.json"])

  test "create writes no per-topic registry file and the tree is listed from git", %{ctx: ctx} do
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "x1"})
    assert names(ctx) == ["x1"]
    refute File.exists?(legacy_file(ctx))
  end

  test "create writes the owner line with session, topic, purpose and created time", %{ctx: ctx} do
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "x2", "purpose" => "fix"})
    [w] = Worktree.load(ctx)
    info = Git.owner_info(w["path"])
    assert info["session"] == "s1"
    assert info["topic"] == "t_reg"
    assert info["purpose"] == "fix"
    assert info["created"] =~ ~r/^\d{4}-/
    assert w["owner"] == "s1"
    assert w["purpose"] == "fix"
  end

  test "a not-found name lists the trees here and marks a tree whose branch is merged as landed", %{ctx: ctx, repo: repo} do
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "keep"})
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "done"})
    done = Enum.find(Worktree.load(ctx), &(&1["name"] == "done"))
    File.write!(Path.join(done["path"], "d.txt"), "d\n")
    {_, 0} = System.cmd("git", ~w(add -A), cd: done["path"])
    {_, 0} = System.cmd("git", ~w(commit -q -m d), cd: done["path"])
    # the branch is merged into main but its tree is still on disk
    {_, 0} = System.cmd("git", ["merge", "-q", "--ff-only", done["branch"]], cd: repo)

    assert {:error, e} = Worktree.run(ctx, %{"op" => "commit", "name" => "nope", "message" => "m"})
    assert e =~ "no worktree named nope"
    assert e =~ "keep"
    assert e =~ "done (landed)"
  end

  test "a tree from before owner lines gets its owner once, from the old registry, and the file is kept", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "old"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/t_reg/old", path, "HEAD"], cd: repo)
    File.mkdir_p!(Path.dirname(legacy_file(ctx)))

    body = %{"schema" => "polianka.worktrees/1",
             "worktrees" => [%{"name" => "old", "path" => path, "owner" => "s9", "purpose" => "old job",
                               "created_at" => "2026-01-01T00:00:00Z"}]}
    File.write!(legacy_file(ctx), JSON.encode!(body))

    assert [w] = Worktree.load(ctx)
    assert w["owner"] == "s9"
    assert w["purpose"] == "old job"
    assert Git.owner_info(path)["session"] == "s9"
    assert File.exists?(legacy_file(ctx))
  end

  # report-4a: the tree and branch existed but create died before registering it
  test "create adopts a tree left on disk on its own branch, and land works for it", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "report-4a"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/t_reg/report-4a", path, "HEAD"], cd: repo)
    assert names(ctx) == ["report-4a"]
    assert {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "report-4a"})
    assert t =~ "created"
    assert names(ctx) == ["report-4a"]
    File.write!(Path.join(path, "b.txt"), "b\n")
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "commit", "name" => "report-4a", "message" => "b"})
    {_, 0} = System.cmd("git", ["checkout", "-q", "--detach"], cd: repo)
    assert {:ok, %{"text" => lt}} = Tools.call(ctx, "hub_worktree", %{"op" => "land", "name" => "report-4a", "tests" => "none"})
    assert lt =~ "anded"
    # land moves main only: the detached release checkout keeps its files
    assert {_, 0} = System.cmd("git", ["cat-file", "-e", "main:b.txt"], cd: repo)
    refute File.exists?(Path.join(repo, "b.txt"))
  end

  test "create refuses a tree on disk on another branch", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "other"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "elsewhere", path, "HEAD"], cd: repo)
    assert {:error, e} = Worktree.run(ctx, %{"op" => "create", "name" => "other"})
    assert e =~ "exists"
  end
end
