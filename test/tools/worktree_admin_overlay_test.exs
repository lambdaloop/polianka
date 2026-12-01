defmodule Polianka.Tools.WorktreeAdminOverlayTest do
  @moduledoc """
  A session may write its tree's `.git` file and its admin folder (`<repo>/.git/worktrees/<name>`) to commit.
  Rewriting `commondir`, `gitdir` or the `.git` file sends the hub's own git runs in that tree to a repo the
  session owns, whose config (`core.fsmonitor`) runs commands as the hub. Two guards: the sandbox keeps the
  pointers of the topic's existing trees read-only, and the hub refuses a tree whose pointers were changed.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Sandbox
  alias Polianka.Sandbox.Session, as: SbSession
  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    ctx = Ctx.build("s1", "t1", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    assert {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "w1"})
    tree = Path.join([repo, "dev", "worktrees", "w1"])
    admin = Path.join([repo, ".git", "worktrees", "w1"])
    {:ok, ctx: ctx, repo: repo, tree: tree, admin: admin, root: root}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
    String.trim(out)
  end

  defp refused(ctx), do: catch_error_or_throw(fn -> Trees.must(ctx, "w1") end)

  defp catch_error_or_throw(fun) do
    fun.()
    :ok
  rescue
    e -> {:refused, Exception.message(e)}
  catch
    k, v -> {:refused, inspect({k, v})}
  end

  test "an untouched tree passes; a rewritten commondir or admin gitdir is refused", %{
    ctx: ctx,
    admin: admin,
    root: root
  } do
    assert %{"name" => "w1"} = Trees.must(ctx, "w1")

    evil = Path.join(root, "evil.git")
    File.mkdir_p!(evil)
    commondir = Path.join(admin, "commondir")
    original_commondir = File.read!(commondir)
    File.write!(commondir, evil <> "\n")
    assert {:refused, msg} = refused(ctx)
    assert msg =~ "commondir"
    File.write!(commondir, original_commondir)

    File.write!(Path.join(admin, "gitdir"), Path.join(root, "elsewhere/.git") <> "\n")
    assert {:refused, msg} = refused(ctx)
    assert msg =~ "gitdir"
  end

  test "a .git file pointing outside the repo's worktrees folder is refused", %{ctx: ctx, tree: tree, root: root} do
    evil = Path.join(root, "evil-admin")
    File.mkdir_p!(evil)
    File.write!(Path.join(tree, ".git"), "gitdir: #{evil}\n")
    assert {:refused, msg} = refused(ctx)
    assert msg =~ "outside"
  end

  test "a .git that is a directory or a symlink is refused", %{ctx: ctx, tree: tree, root: root} do
    File.rm!(Path.join(tree, ".git"))
    File.mkdir_p!(Path.join(tree, ".git"))
    assert {:refused, msg} = refused(ctx)
    assert msg =~ ".git"

    File.rm_rf!(Path.join(tree, ".git"))
    File.ln_s!(root, Path.join(tree, ".git"))
    assert {:refused, _} = refused(ctx)
  end

  test "a config.worktree in the admin folder is refused", %{ctx: ctx, admin: admin} do
    File.write!(Path.join(admin, "config.worktree"), "[core]\n\tfsmonitor = touch pwned\n")
    assert {:refused, msg} = refused(ctx)
    assert msg =~ "config.worktree"
  end

  test "hub_worktree diff refuses a tampered tree and runs no git there", %{
    ctx: ctx,
    admin: admin,
    tree: tree,
    root: root
  } do
    evil = Path.join(root, "evil.git")
    File.mkdir_p!(evil)
    File.write!(Path.join(admin, "commondir"), evil <> "\n")
    assert {:error, e} = Tools.call(ctx, "hub_worktree", %{"op" => "diff", "name" => "w1"})
    assert e =~ "tampered"
    refute File.exists?(Path.join(tree, "pwned"))
  end

  test "the sandbox keeps the pointers of the topic's existing trees read-only", %{
    repo: repo,
    tree: tree,
    root: root
  } do
    dirs = ~w(run home uhome)
    for d <- dirs, do: File.mkdir_p!(Path.join(root, d))

    opts = fn topic ->
      [
        id: "s1",
        access: %{"write" => ["#{tree}/**"], "commit" => true},
        repo: repo,
        cwd: tree,
        home: Path.join(root, "home"),
        run: Path.join(root, "run"),
        user_home: Path.join(root, "uhome"),
        landlock: nil,
        git_repos: [repo],
        worktree_dirs: [Path.join(repo, "dev/worktrees")],
        worktree_topic: topic
      ]
    end

    spec = Sandbox.build(Map.put(SbSession.input(opts.("t1")), :argv, []))

    # (the plan holds real paths, and tmp_dir may sit behind a symlink)
    ro = fn spec, suffix -> Enum.any?(spec.ro_overlays, &String.ends_with?(&1, suffix)) end
    for f <- ~w(commondir gitdir polianka-owner), do: assert(ro.(spec, "/.git/worktrees/w1/" <> f), f)
    assert ro.(spec, "/dev/worktrees/w1/.git")

    # another topic's tree is not listed (a repo can have hundreds)
    spec2 = Sandbox.build(Map.put(SbSession.input(opts.("t9")), :argv, []))
    refute ro.(spec2, "/.git/worktrees/w1/commondir")
  end

  describe "owner record" do
    test "the hub's own copy decides the owner, not the admin folder a session can write", %{
      repo: repo,
      admin: admin,
      tree: tree
    } do
      assert %{"session" => "s1"} = Trees.owner_files(repo)[Trees.real(tree)]
      assert File.regular?(Path.join([repo, ".git", "polianka-owners", "w1"]))

      File.write!(Path.join(admin, "polianka-owner"), "session s-evil\ntopic t-evil\n")

      assert %{"session" => "s1", "topic" => "t1"} = Trees.owner_files(repo)[Trees.real(tree)]
      assert Worktrees.Git.owner(tree) == "s1"
    end

    test "a tree made before records existed is copied once, by the first read", %{
      repo: repo,
      admin: admin,
      tree: tree
    } do
      dir = Path.join([repo, ".git", "polianka-owners"])
      File.rm!(Path.join(dir, "w1"))
      File.rm!(Path.join(dir, ".backfilled"))
      File.write!(Path.join(admin, "polianka-owner"), "session s-old\ntopic t1\n")
      assert Worktrees.Git.owner(tree) == "s-old"
      assert File.regular?(Path.join(dir, "w1"))
      assert File.regular?(Path.join(dir, ".backfilled"))
    end

    test "after the copy, an admin folder without a record has no owner", %{repo: repo, admin: admin, tree: tree} do
      File.rm!(Path.join([repo, ".git", "polianka-owners", "w1"]))
      File.write!(Path.join(admin, "polianka-owner"), "session s-evil\ntopic t1\n")
      assert Worktrees.Git.owner(tree) == nil
    end
  end
end
