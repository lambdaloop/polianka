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
    {:ok, ctx: ctx}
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
end
