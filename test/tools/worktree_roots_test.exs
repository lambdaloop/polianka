defmodule Polianka.Tools.WorktreeRootsTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Tools.Worktree.Trees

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
      File.rm_rf(base)
    end)

    ctx = Ctx.build("s1", "t_roots", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, ctx: ctx, sib: sib, base: base}
  end

  defp init!(r) do
    File.mkdir_p!(r)

    for a <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)],
        do: {_, 0} = System.cmd("git", a, cd: r)

    File.write!(Path.join(r, "a.txt"), "a\n")
    {_, 0} = System.cmd("git", ~w(add a.txt), cd: r)
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: r)
  end

  test "M2: a sibling repo outside the root folder is bad_repo until its project root is approved", %{
    ctx: ctx,
    sib: sib,
    base: base
  } do
    assert {:error, e} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "s1", "repo" => sib})
    assert e =~ "bad_repo"
    Polianka.ProjectRoots.record("t_roots", [%{"path" => Path.join(base, "projects"), "by" => "human", "at" => "x"}])
    assert Polianka.ProjectRoots.for_topic("t_roots") == [Path.join(base, "projects")]
    assert {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "s1", "repo" => sib})
    assert t =~ "Worktree s1 created"
    # it lives in the repo it belongs to, and the message gives the absolute path
    wt = Path.join([sib, "dev", "worktrees", "s1"])
    assert File.dir?(wt)
    assert t =~ "created at #{wt} (repo #{sib})"
    refute File.exists?(Path.join([ctx.wt_root, "dev", "worktrees", "s1"]))
    # another topic's roots do not count
    ctx2 =
      Ctx.build("s2", "t_other", ctx.cwd, "build",
        wt_root: ctx.wt_root,
        budget_ms: 120_000,
        emit: fn _, _, _, _ -> :ok end
      )

    assert {:error, e2} = Tools.call(ctx2, "hub_worktree", %{"op" => "create", "name" => "s2", "repo" => sib})
    assert e2 =~ "bad_repo"
  end

  test "the sandbox binds dev/worktrees of the topic repo and approved roots up front", %{
    ctx: ctx,
    sib: sib,
    base: base
  } do
    Polianka.ProjectRoots.record("t_wtd", [%{"path" => sib, "by" => "human", "at" => "x"}])
    repo = ctx.cwd
    dirs = Polianka.Edge.Runtime.worktree_dirs(%{}, repo, "t_wtd")
    assert dirs == [Path.join([repo, "dev", "worktrees"]), Path.join([sib, "dev", "worktrees"])]
    # no git repo there, no bind; write: false sessions get none
    assert Polianka.Edge.Runtime.worktree_dirs(%{}, base, nil) == []
    assert Polianka.Edge.Runtime.worktree_dirs(%{"write" => false}, repo, "t_wtd") == []

    inp =
      Polianka.Sandbox.Session.input(
        id: "s9",
        access: %{},
        cwd: repo,
        run: Path.join(base, "run"),
        landlock: nil,
        worktree_dirs: dirs
      )

    for d <- dirs do
      assert d in inp.access["write"]
      assert File.dir?(d)
    end
  end

  test "a repo nested in the topic's repo resolves to the enclosing repo whose dev/worktrees is granted", %{base: base} do
    outer = Path.join(base, "outer")
    inner = Path.join(outer, "dev")
    for r <- [outer, inner], do: init!(r)
    ctx = Ctx.build("s3", "t_nest", outer, "build", wt_root: outer, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)

    assert {:ok, %{"text" => t}} =
             Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "nest1", "repo" => inner})

    wt = Path.join([outer, "dev", "worktrees", "nest1"])
    assert File.dir?(wt)
    assert t =~ "created at #{wt} (repo #{outer})"
    refute File.exists?(Path.join([inner, "dev", "worktrees", "nest1"]))
  end

  test "project_roots/1 prefers ctx :project_roots" do
    assert Polianka.Tools.Worktree.project_roots(%{project_roots: ["/a/b/c"], topic: "x"}) == ["/a/b/c"]
    assert Polianka.Tools.Worktree.project_roots(%{}) == []
  end

  test "a folder that is not a repo does not stand for the repo it sits in" do
    {real, 0} =
      System.cmd("realpath", ["-m", Path.join(System.tmp_dir!(), "wtr_loose_#{System.unique_integer([:positive])}")],
        env: Polianka.SafeEnv.env()
      )

    base = String.trim(real)
    outer = Path.join(base, "outer")
    loose = Path.join(outer, "loose")
    inner = Path.join(loose, "inner")
    init!(outer)
    init!(inner)
    on_exit(fn -> File.rm_rf(base) end)
    # outer is a repo, loose is a plain folder inside it, inner is a repo inside loose: only inner is known
    assert Trees.known_repos(%{wt_root: loose}) == [inner]
  end

  test "a repo folder with a .git directory is its own checkout, and a worktree folder resolves to its main checkout" do
    {real, 0} =
      System.cmd("realpath", ["-m", Path.join(System.tmp_dir!(), "wtr_own_#{System.unique_integer([:positive])}")],
        env: Polianka.SafeEnv.env()
      )

    base = String.trim(real)
    main = Path.join(base, "main")
    wt = Path.join(base, "wtkid")
    init!(main)
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", "-b", "side", wt], cd: main, env: Polianka.SafeEnv.env())
    on_exit(fn -> File.rm_rf(base) end)
    # main has a .git directory, so it is its own checkout; wtkid has a .git file and resolves to main
    assert Trees.known_repos(%{wt_root: base}) == [main]
  end
end
