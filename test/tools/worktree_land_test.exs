defmodule Polianka.Tools.WorktreeLandTest do
  @moduledoc """
  land moves the main branch under the land lock: with update-ref when the release checkout is detached (its files
  are not touched), with a fast-forward merge in it when it is on main (rethink part B, spec rule 1). Covers the
  checkout on main, a switch to main during the check, overlapping local edits, two lands racing, adopt copying
  uncommitted work out of the release checkout, and the main branch read from git config.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 600_000

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wtl_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    on_exit(fn -> File.rm_rf(root) end)
    # create and land run git on NFS under 8-BEAM load; the 10 s default replies "still running"
    ctx = Ctx.build("s1", "t1", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    # a session's land needs commit in its access bound; sandboxes are off in tests, so this bound is nil and allowed.
    # tool calls run in a budget worker outside the test's $callers, so this seam is app env, not put_test
    Application.put_env(:polianka, :test_land_check_scope_of, fn _ -> {:ok, %{sandbox: nil, roots: []}} end)
    on_exit(fn -> Application.delete_env(:polianka, :test_land_check_scope_of) end)
    {:ok, root: root, repo: repo, ctx: ctx}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  defp tree_path(repo, name), do: Path.join([repo, "dev", "worktrees", name])

  defp tree_commit(ctx, repo, name, file, body) do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => name})
    path = tree_path(repo, name)
    File.write!(Path.join(path, file), body)
    git!(path, ["add", file])
    git!(path, ["commit", "-q", "-m", "add #{file}"])
    path
  end

  test "land fast-forwards a release checkout that is on main: HEAD, index and files move together",
       %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "rb1", "x.txt", "x\n")

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "rb1", "tests" => "t", "check" => "true"})
    assert git!(repo, ~w(rev-parse --abbrev-ref HEAD)) == "main"
    assert git!(repo, ~w(rev-parse HEAD)) == git!(repo, ~w(rev-parse refs/heads/main))
    assert git!(repo, ~w(log -1 --format=%s main)) == "add x.txt"
    assert File.read!(Path.join(repo, "x.txt")) == "x\n"
    assert git!(repo, ~w(status --porcelain --untracked-files=no)) == ""
  end

  test "land fast-forwards the release checkout when it switches to main during the check",
       %{ctx: ctx, repo: repo} do
    git!(repo, ~w(checkout -q --detach))
    tree_commit(ctx, repo, "rb2", "x.txt", "x\n")
    # the check runs after land saw a detached checkout; it puts the release checkout on main, where a bare
    # update-ref would leave the index and files at the old main
    check = "git -C #{repo} checkout -q main"

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "rb2", "tests" => "t", "check" => check})
    assert git!(repo, ~w(rev-parse --abbrev-ref HEAD)) == "main"
    assert git!(repo, ~w(rev-parse HEAD)) == git!(repo, ~w(rev-parse refs/heads/main))
    assert git!(repo, ~w(log -1 --format=%s main)) == "add x.txt"
    assert File.read!(Path.join(repo, "x.txt")) == "x\n"
    assert git!(repo, ~w(status --porcelain --untracked-files=no)) == ""
  end

  test "land refuses before the check when uncommitted edits on main overlap the landed files, and moves nothing",
       %{ctx: ctx, repo: repo, root: root} do
    tree_commit(ctx, repo, "rb3", "a.txt", "landed\n")
    before = git!(repo, ~w(rev-parse refs/heads/main))
    File.write!(Path.join(repo, "a.txt"), "local\n")
    marker = Path.join(root, "check-ran")

    assert {:error, e} =
             wt(manager(ctx), %{"op" => "land", "name" => "rb3", "tests" => "t", "check" => "touch #{marker}"})

    assert e =~ "uncommitted edits to a.txt"
    assert e =~ "Nothing ran and nothing landed"
    assert e =~ "a.txt in no worktree"
    refute File.exists?(marker)
    assert git!(repo, ~w(rev-parse refs/heads/main)) == before
    assert git!(repo, ~w(rev-parse HEAD)) == before
    assert File.read!(Path.join(repo, "a.txt")) == "local\n"
  end

  test "the early land refusal names the worktree that holds the same uncommitted edit", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "rb5", "a.txt", "landed\n")
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "holder"})
    File.write!(Path.join(tree_path(repo, "holder"), "a.txt"), "local\n")
    File.write!(Path.join(repo, "a.txt"), "local\n")

    assert {:error, e} = wt(manager(ctx), %{"op" => "land", "name" => "rb5", "tests" => "t", "check" => "true"})
    assert e =~ "a.txt in worktree holder"
  end

  test "land refuses a tree whose HEAD no longer descends from main after the check, and moves nothing",
       %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "rb4", "x.txt", "x\n")
    before = git!(repo, ~w(rev-parse refs/heads/main))
    # the check runs in the tree: it swaps the tree's branch for an unrelated root commit
    check = "git checkout -q --orphan other && git rm -rfq . && git commit -q --allow-empty -m unrelated"

    assert {:error, e} = wt(manager(ctx), %{"op" => "land", "name" => "rb4", "tests" => "t", "check" => check})
    assert e =~ "no longer descends"
    assert git!(repo, ~w(rev-parse refs/heads/main)) == before
  end

  test "a rebase whose git call dies is run again and lands, not reported as a conflict",
       %{ctx: ctx, repo: repo, root: root} do
    tree_commit(ctx, repo, "rd1", "x.txt", "x\n")
    # main moves on, so the land must rebase. The first rebase exits 127, what a git call killed by a stray :epipe
    # reports; every later git call runs the real git
    File.write!(Path.join(repo, "other.txt"), "o\n")
    git!(repo, ~w(add other.txt))
    git!(repo, ~w(commit -q -m other))

    real = System.find_executable("git")
    mark = Path.join(root, "rebase_died")
    fake = Path.join(root, "git_dies_once")

    File.write!(fake, """
    #!/bin/sh
    # argv: -C <dir> <subcommand> ...
    if [ "$3" = "rebase" ] && [ "$4" != "--abort" ] && [ ! -e "#{mark}" ]; then
      : > "#{mark}"
      exit 127
    fi
    exec "#{real}" "$@"
    """)

    File.chmod!(fake, 0o755)
    System.put_env("PE_GIT_BIN", fake)
    on_exit(fn -> System.delete_env("PE_GIT_BIN") end)

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "rd1", "tests" => "t", "check" => "true"})
    assert File.exists?(mark)
    assert git!(repo, ~w(log -1 --format=%s main)) == "add x.txt"
    assert File.read!(Path.join(repo, "x.txt")) == "x\n"
  end

  test "two lands racing both land: each rebases on the main the other left", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "ra", "x.txt", "x\n")
    tree_commit(ctx, repo, "rb", "y.txt", "y\n")
    git!(repo, ~w(checkout -q --detach))

    run = fn name ->
      Task.async(fn -> wt(ctx, %{"op" => "land", "name" => name, "tests" => "unit"}) end)
    end

    results = [run.("ra"), run.("rb")] |> Enum.map(&Task.await(&1, 120_000))
    assert [{:ok, _}, {:ok, _}] = results
    subjects = git!(repo, ~w(log --format=%s main))
    assert subjects =~ "add x.txt"
    assert subjects =~ "add y.txt"
    assert git!(repo, ~w(status --porcelain)) == ""
    refute File.exists?(Path.join(repo, "x.txt"))
  end

  @tag timeout: 600_000
  test "three sequential lands leave the release checkout clean after every land", %{ctx: ctx, repo: repo} do
    git!(repo, ~w(checkout -q --detach))

    for i <- 1..3 do
      name = "seq#{i}"
      tree_commit(ctx, repo, name, "f#{i}.txt", "#{i}\n")
      assert {:ok, _} = wt(ctx, %{"op" => "land", "name" => name, "tests" => "unit"})
      assert git!(repo, ~w(status --porcelain --untracked-files=no)) == "", "dirty after land #{i}"
    end

    assert git!(repo, ~w(rev-list --count main)) == "4"
    assert git!(repo, ["status", "--porcelain", "--", ".", ":(exclude)dev/worktrees"]) == ""
  end

  test "adopt copies the uncommitted diff and untracked source into a new tree, and leaves the release checkout alone",
       %{ctx: ctx, repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/u.ex"), "defmodule U do\nend\n")
    File.mkdir_p!(Path.join(repo, "dev"))
    File.write!(Path.join(repo, "dev/note.txt"), "scratch\n")
    # the tree itself appears as untracked under dev/worktrees; the rest of the release status must not change
    status = fn ->
      git!(repo, ["status", "--porcelain", "--untracked-files=all", "--", ".", ":(exclude)dev/worktrees"])
    end

    status_before = status.()
    head_before = git!(repo, ~w(rev-parse HEAD))

    assert {:ok, res} = wt(ctx, %{"op" => "adopt", "name" => "ad1", "cwd" => repo})
    assert res["text"] =~ "tracked diff applied"
    assert res["text"] =~ "1 untracked file copied"

    path = tree_path(repo, "ad1")
    assert File.read!(Path.join(path, "a.txt")) == "changed\n"
    assert File.read!(Path.join(path, "lib/u.ex")) == "defmodule U do\nend\n"
    refute File.exists?(Path.join(path, "dev/note.txt"))
    assert git!(path, ~w(rev-parse HEAD)) == head_before

    assert git!(repo, ~w(rev-parse HEAD)) == head_before
    assert File.read!(Path.join(repo, "a.txt")) == "changed\n"
    assert status.() == status_before
  end

  test "the land target is the main branch from git config, not the checked-out one", %{ctx: ctx, repo: repo} do
    git!(repo, ~w(branch side))
    git!(repo, ~w(config polianka.main side))
    File.write!(Path.join(repo, "c.txt"), "c\n")
    git!(repo, ~w(add c.txt))
    git!(repo, ~w(commit -q -m c))

    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "cfg1"})
    path = tree_path(repo, "cfg1")
    assert git!(path, ~w(rev-parse HEAD)) == git!(repo, ~w(rev-parse refs/heads/side))
  end

  describe "the repo's own land check" do
    test "git config polianka.landcheck runs when the caller passes no check, and a failure blocks the land",
         %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      marker = Path.join(root, "ran")
      git!(repo, ["config", "polianka.landcheck", "echo ran > #{marker}; exit 3"])
      tree_commit(ctx, repo, "lc1", "x.txt", "x\n")
      before = git!(repo, ~w(rev-parse refs/heads/main))

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "lc1"})
      assert e =~ "failed" and e =~ "exit 3"
      assert File.read!(marker) == "ran\n"
      assert git!(repo, ~w(rev-parse refs/heads/main)) == before

      git!(repo, ["config", "polianka.landcheck", "echo ran > #{marker}"])
      File.rm!(marker)
      assert {:ok, r} = wt(ctx, %{"op" => "land", "name" => "lc1"})
      assert is_binary(r) or is_map(r)
      assert File.exists?(marker)
    end

    test "the :repos config land_check wins over git config", %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      marker = Path.join(root, "cfg_ran")
      git!(repo, ["config", "polianka.landcheck", "exit 9"])
      Application.put_env(:polianka, :repos, %{repo => %{"land_check" => "echo cfg > #{marker}"}})
      on_exit(fn -> Application.delete_env(:polianka, :repos) end)
      tree_commit(ctx, repo, "lc3", "y.txt", "y\n")

      assert {:ok, _} = wt(ctx, %{"op" => "land", "name" => "lc3"})
      assert File.read!(marker) == "cfg\n"
    end

    test "a session's land runs the main checkout's scripts/land_check.sh, not the tree's own copy",
         %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      trusted = Path.join(root, "trusted-ran")
      pwned = Path.join(root, "tree-ran")
      File.mkdir_p!(Path.join(repo, "scripts"))
      File.write!(Path.join(repo, "scripts/land_check.sh"), "#!/bin/sh\ntouch #{trusted}\n")
      git!(repo, ~w(add scripts))
      git!(repo, ~w(commit -q -m script))
      assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "lc2"})
      path = tree_path(repo, "lc2")
      File.mkdir_p!(Path.join(path, "scripts"))
      File.write!(Path.join(path, "scripts/land_check.sh"), "#!/bin/sh\ntouch #{pwned}\n")
      git!(path, ~w(add scripts))
      git!(path, ~w(commit -q -m script))

      assert {:ok, _} = wt(ctx, %{"op" => "land", "name" => "lc2"})
      assert File.exists?(trusted)
      refute File.exists?(pwned)
    end

    test "a session may not name its own check command, the manager may", %{ctx: ctx, repo: repo, root: root} do
      git!(repo, ~w(checkout -q --detach))
      marker = Path.join(root, "caller-ran")
      tree_commit(ctx, repo, "lc4", "x.txt", "x\n")

      assert {:error, e} =
               wt(ctx, %{"op" => "land", "name" => "lc4", "tests" => "t", "check" => "touch #{marker}"})

      assert e =~ "manager"
      refute File.exists?(marker)

      assert {:error, e} =
               wt(ctx, %{"op" => "merge", "from" => "main", "into" => "lc4", "check" => "touch #{marker}"})

      assert e =~ "manager"
      refute File.exists?(marker)

      mgr = Ctx.build("m", "t1", repo, "manager", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
      assert {:ok, _} = wt(mgr, %{"op" => "land", "name" => "lc4", "tests" => "t", "check" => "touch #{marker}"})
      assert File.exists?(marker)
    end

    test "no check configured and no tests named still refuses", %{ctx: ctx, repo: repo} do
      git!(repo, ~w(checkout -q --detach))
      tree_commit(ctx, repo, "lc3", "x.txt", "x\n")
      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "lc3"})
      assert e =~ "say what you ran"
    end
  end

  test "three lands at once queue: each runs its check once, in turn, and all land", %{ctx: ctx, repo: repo, root: root} do
    names = ~w(q1 q2 q3)
    for n <- names, do: tree_commit(ctx, repo, n, "#{n}.txt", "#{n}\n")
    log = Path.join(root, "checks.log")
    check = "echo $(basename $PWD) >> #{log}; sleep 1"

    started = System.monotonic_time(:millisecond)

    results =
      names
      |> Enum.map(fn n ->
        Task.async(fn ->
          mgr =
            Ctx.build("m#{n}", ctx.topic, ctx.cwd, "manager",
              wt_root: ctx[:wt_root],
              budget_ms: 900_000,
              emit: fn _, _, _, _ -> :ok end
            )

          wt(mgr, %{"op" => "land", "name" => n, "tests" => "t", "check" => check})
        end)
      end)
      |> Enum.map(&Task.await(&1, 900_000))

    elapsed = System.monotonic_time(:millisecond) - started
    checks = log |> File.read!() |> String.split("\n", trim: true)

    IO.puts(
      "LAND_QUEUE_MEASURE elapsed_ms=#{elapsed} landed=#{Enum.count(results, &match?({:ok, _}, &1))} checks=#{length(checks)} order=#{Enum.join(checks, ",")}"
    )

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert Enum.sort(checks) == names
    assert git!(repo, ~w(log --format=%s -3 main)) != ""
    assert File.read!(Path.join(repo, "q3.txt")) == "q3\n"
  end

  describe "the commit gate" do
    test "a session whose access bound has commit off cannot land its tree", %{ctx: ctx, repo: repo} do
      Application.put_env(:polianka, :test_land_check_scope_of, fn _ ->
        {:ok, %{sandbox: %{access: %{"commit" => false}}, roots: []}}
      end)

      git!(repo, ~w(checkout -q --detach))
      git!(repo, ["config", "polianka.landcheck", "true"])
      tree_commit(ctx, repo, "cg1", "x.txt", "x\n")
      before = git!(repo, ~w(rev-parse refs/heads/main))

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "cg1", "tests" => "t"})
      assert e =~ "commit is off" and e =~ "manager"
      assert git!(repo, ~w(rev-parse refs/heads/main)) == before
    end

    test "a session whose access bound has commit on passes the gate and reaches its sandboxed check", %{
      ctx: ctx,
      repo: repo
    } do
      # bwrap cannot nest in the test environment, so the sandboxed check cannot finish here; the live
      # land covers the full path. This test pins the gate: commit on is not refused, the land stops at the
      # sandbox check (a minimal input cannot be built), and main is untouched.
      Application.put_env(:polianka, :test_land_check_scope_of, fn _ ->
        {:ok, %{sandbox: %{access: %{"commit" => true}}, roots: []}}
      end)

      git!(repo, ~w(checkout -q --detach))
      git!(repo, ["config", "polianka.landcheck", "true"])
      tree_commit(ctx, repo, "cg2", "x.txt", "x\n")
      before = git!(repo, ~w(rev-parse refs/heads/main))

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "cg2", "tests" => "t"})
      assert e =~ "the land check was not run"
      refute e =~ "not landed"
      assert git!(repo, ~w(rev-parse refs/heads/main)) == before
    end

    test "the manager lands a tree even when the session's commit bound is off", %{ctx: ctx, repo: repo} do
      Application.put_env(:polianka, :test_land_check_scope_of, fn _ ->
        {:ok, %{sandbox: %{access: %{"commit" => false}}, roots: []}}
      end)

      tree_commit(ctx, repo, "cg3", "x.txt", "x\n")
      assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "cg3", "tests" => "t", "check" => "true"})
      assert git!(repo, ~w(log -1 --format=%s main)) == "add x.txt"
    end

    test "a session whose access bound cannot be read is refused", %{ctx: ctx, repo: repo} do
      Application.put_env(:polianka, :test_land_check_scope_of, fn _ -> {:error, "the hub holds no runtime"} end)
      tree_commit(ctx, repo, "cg4", "x.txt", "x\n")

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "cg4", "tests" => "t"})
      assert e =~ "could not be read"
    end

    test "a sandboxed session with no sandbox input is refused", %{ctx: ctx, repo: repo} do
      tree_commit(ctx, repo, "cg5", "x.txt", "x\n")
      Application.put_env(:polianka, :sandbox, true)
      on_exit(fn -> Application.put_env(:polianka, :sandbox, false) end)
      Application.put_env(:polianka, :test_land_check_scope_of, fn _ -> {:ok, %{sandbox: nil, roots: []}} end)

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "cg5", "tests" => "t"})
      assert e =~ "no sandbox"
    end
  end

  defp manager(ctx),
    do:
      Ctx.build(ctx.session_id, ctx.topic, ctx.cwd, "manager",
        wt_root: ctx[:wt_root],
        budget_ms: ctx[:budget_ms],
        emit: ctx[:emit]
      )
end
