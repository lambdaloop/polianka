defmodule Polianka.Tools.WorktreeRestartLandTest do
  @moduledoc """
  land after a hub restart: a sibling repo inside the topic's approved project root is found with no Repo process
  running (the restart clears them and the topic root does not contain it), and a land with `repo` looks the tree up
  in that repo.
  """
  use ExUnit.Case, async: false

  # creates and commits run git on NFS under 8-BEAM load: the 60 s ExUnit default timed out (see prune_test)
  @moduletag timeout: 180_000

  alias Polianka.ProjectRoots
  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  setup do
    base = Path.join(System.tmp_dir!(), "wtrl_#{System.unique_integer([:positive])}") |> Path.expand()
    root = Path.join(base, "home")
    repo = Path.join(root, "repo")
    sib = Path.join([base, "projects", "sib"])
    for r <- [repo, sib], do: init!(r)
    prev = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, Path.join(base, "data"))
    start_supervised!(Worktrees)

    on_exit(fn ->
      if prev, do: Application.put_env(:polianka, :data_dir, prev), else: Application.delete_env(:polianka, :data_dir)
      File.rm_rf(base)
    end)

    ProjectRoots.record("t_restart", [%{"path" => Path.join(base, "projects"), "by" => "human", "at" => "x"}])
    ctx = Ctx.build("s1", "t_restart", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, ctx: ctx, repo: repo, sib: sib}
  end

  defp init!(r) do
    File.mkdir_p!(r)
    git!(r, ~w(init -q -b main))
    git!(r, ~w(config user.email t@t))
    git!(r, ~w(config user.name t))
    File.write!(Path.join(r, "a.txt"), "a\n")
    git!(r, ~w(add a.txt))
    git!(r, ~w(commit -q -m init))
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [])
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  # a hub restart: the Worktrees supervisor and its Repo processes start empty
  defp restart! do
    stop_supervised!(Worktrees)
    start_supervised!(Worktrees)
  end

  defp sib_tree_commit!(ctx, sib, name, file) do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => name, "repo" => sib})
    path = Path.join([sib, "dev", "worktrees", name])
    File.write!(Path.join(path, file), "x\n")
    git!(path, ["add", file])
    git!(path, ["commit", "-q", "-m", "add #{file}"])
    path
  end

  test "land in a sibling repo works right after a hub restart, with no repo argument", %{ctx: ctx, sib: sib} do
    sib_tree_commit!(ctx, sib, "s1", "x.txt")

    restart!()

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "s1", "tests" => "t", "check" => "true"})
    assert git!(sib, ~w(log -1 --format=%s main)) == "add x.txt"
    refute File.dir?(Path.join([sib, "dev", "worktrees", "s1"]))
  end

  test "land with repo looks the tree up in that repo after a hub restart", %{ctx: ctx, repo: repo, sib: sib} do
    sib_tree_commit!(ctx, sib, "s2", "y.txt")
    main_before = git!(repo, ~w(rev-parse refs/heads/main))

    restart!()

    assert {:ok, _} =
             wt(manager(ctx), %{"op" => "land", "name" => "s2", "repo" => sib, "tests" => "t", "check" => "true"})

    assert git!(sib, ~w(log -1 --format=%s main)) == "add y.txt"
    assert git!(repo, ~w(rev-parse refs/heads/main)) == main_before
  end

  defp manager(ctx),
    do:
      Ctx.build(ctx.session_id, ctx.topic, ctx.cwd, "manager",
        wt_root: ctx[:wt_root],
        budget_ms: ctx[:budget_ms],
        emit: ctx[:emit]
      )
end
