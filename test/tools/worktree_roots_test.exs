defmodule Polianka.Tools.WorktreeRootsTest do
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.Ctx

  setup do
    base = Path.join(System.tmp_dir!(), "wtr_#{System.unique_integer([:positive])}") |> Path.expand()
    root = Path.join(base, "home")
    repo = Path.join(root, "repo")
    sib = Path.join([base, "projects", "sib"])
    for r <- [repo, sib], do: init!(r)
    prev = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, Path.join(base, "data"))
    start_supervised!(Polianka.Worktrees)
    on_exit(fn ->
      if prev, do: Application.put_env(:polianka, :data_dir, prev), else: Application.delete_env(:polianka, :data_dir)
      File.rm_rf!(base)
    end)
    ctx = Ctx.build("s1", "t_roots", repo, "build", wt_root: root, emit: fn _, _, _, _ -> :ok end)
    {:ok, ctx: ctx, sib: sib, base: base}
  end

  defp init!(r) do
    File.mkdir_p!(r)
    for a <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)], do: {_, 0} = System.cmd("git", a, cd: r)
    File.write!(Path.join(r, "a.txt"), "a\n")
    {_, 0} = System.cmd("git", ~w(add a.txt), cd: r)
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: r)
  end

  test "M2: a sibling repo outside the root folder is bad_repo until its project root is approved", %{ctx: ctx, sib: sib, base: base} do
    assert {:error, e} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "s1", "repo" => sib})
    assert e =~ "bad_repo"
    Polianka.ProjectRoots.record("t_roots", [%{"path" => Path.join(base, "projects"), "by" => "human", "at" => "x"}])
    assert Polianka.ProjectRoots.for_topic("t_roots") == [Path.join(base, "projects")]
    assert {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "s1", "repo" => sib})
    assert t =~ "Worktree s1 created"
    # another topic's roots do not count
    ctx2 = Ctx.build("s2", "t_other", ctx.cwd, "build", wt_root: ctx.wt_root, emit: fn _, _, _, _ -> :ok end)
    assert {:error, e2} = Tools.call(ctx2, "hub_worktree", %{"op" => "create", "name" => "s2", "repo" => sib})
    assert e2 =~ "bad_repo"
  end

  test "project_roots/1 prefers ctx :project_roots" do
    assert Polianka.Tools.Worktree.project_roots(%{project_roots: ["/a/b/c"], topic: "x"}) == ["/a/b/c"]
    assert Polianka.Tools.Worktree.project_roots(%{}) == []
  end
end
