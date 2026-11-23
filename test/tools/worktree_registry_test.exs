defmodule Polianka.Tools.WorktreeRegistryTest do
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}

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
      File.rm_rf!(base)
    end)
    ctx = Ctx.build("s1", "t_reg", repo, "build", wt_root: base, emit: fn _, _, _, _ -> :ok end)
    {:ok, ctx: ctx, repo: repo, base: base}
  end

  defp names(ctx), do: Worktree.load(ctx) |> Enum.map(& &1["name"]) |> Enum.sort()

  test "concurrent registry writes lose no entry", %{ctx: ctx} do
    1..40
    |> Enum.map(fn i -> Task.async(fn -> Worktree.mutate(ctx, fn l -> {l ++ [%{"name" => "n#{i}"}], :ok} end) end) end)
    |> Enum.each(&Task.await/1)
    assert length(names(ctx)) == 40
  end

  # report-4a: the tree and branch existed but create died before registering it
  test "create re-registers a tree left on disk unregistered, and land works for it", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "report-4a"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "polianka/wt/t_reg/report-4a", path, "HEAD"], cd: repo)
    assert names(ctx) == []
    assert {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "report-4a"})
    assert t =~ "created"
    assert names(ctx) == ["report-4a"]
    File.write!(Path.join(path, "b.txt"), "b\n")
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "commit", "name" => "report-4a", "message" => "b"})
    assert {:ok, %{"text" => lt}} = Tools.call(ctx, "hub_worktree", %{"op" => "land", "name" => "report-4a", "tests" => "none"})
    assert lt =~ "anded"
    assert File.exists?(Path.join(repo, "b.txt"))
  end

  test "a tree on disk on another branch is still refused", %{ctx: ctx, repo: repo} do
    path = Path.join([repo, "dev", "worktrees", "other"])
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "elsewhere", path, "HEAD"], cd: repo)
    assert {:error, e} = Worktree.run(ctx, %{"op" => "create", "name" => "other"})
    assert e =~ "exists"
  end

  test "unexpected exceptions come back as tool errors, not crashes", %{ctx: ctx} do
    # a directory where the registry file goes: save's File.rename! raises a non-Fail error
    File.mkdir_p!(Path.join([Worktree.root(ctx), "dev", "topics", "t_reg", "worktrees.json", "x"]))
    assert {:error, e} = Worktree.run(ctx, %{"op" => "create", "name" => "x1"})
    assert e =~ "internal" or e =~ "failed"
  end
end
