defmodule Polianka.Tools.WorktreeLandJobsTest do
  @moduledoc """
  A land is a durable job: its record is written before it waits for the lock, its gate output goes to a log file,
  a result that never reached the session is shown on its next hub_worktree call (once), a failed wake is retried,
  and a land killed mid-way (a restart) ends `interrupted` with nothing moved and is retried by hand. Also the
  registry: a repo whose trees cannot be read reports unavailable, and a failed refresh keeps the last snapshot.
  """
  use ExUnit.Case, async: false

  # git on NFS under 8-BEAM load; the restart test waits for a gate that sleeps 30 s
  @moduletag timeout: 300_000

  alias Polianka.TestWait
  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Tools.Worktree.LandJobs
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wtj_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))

    prev = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, Path.join(root, "data"))
    start_supervised!(Worktrees)

    Application.put_env(:polianka, :test_land_check_scope_of, fn _ -> {:ok, %{sandbox: nil, roots: []}} end)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_land_check_scope_of)
      if prev, do: Application.put_env(:polianka, :data_dir, prev), else: Application.delete_env(:polianka, :data_dir)
      File.rm_rf(root)
    end)

    ctx = Ctx.build("s1", "t1", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, root: root, repo: repo, ctx: ctx}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [])
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  defp manager(ctx),
    do:
      Ctx.build(ctx.session_id, ctx.topic, ctx.cwd, "manager",
        wt_root: ctx[:wt_root],
        budget_ms: ctx[:budget_ms],
        emit: ctx[:emit]
      )

  defp tree_path(repo, name), do: Path.join([repo, "dev", "worktrees", name])

  defp tree_commit(ctx, repo, name, file, body) do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => name})
    path = tree_path(repo, name)
    File.write!(Path.join(path, file), body)
    git!(path, ["add", file])
    git!(path, ["commit", "-q", "-m", "add #{file}"])
    path
  end

  # the latest land record of a tree in topic t1
  defp land_rec(name) do
    LandJobs.list("t1") |> Enum.filter(&(&1["name"] == name)) |> Enum.max_by(& &1["queued_at"], fn -> nil end)
  end

  test "a land records its gate output in a log file and ends landed", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "g1", "g.txt", "g\n")

    assert {:ok, _} =
             wt(manager(ctx), %{"op" => "land", "name" => "g1", "tests" => "t", "check" => "echo gate-marker-7; true"})

    rec = land_rec("g1")
    assert rec["state"] == "landed"
    assert rec["main_sha"] == git!(repo, ~w(rev-parse refs/heads/main))
    assert File.read!(rec["gate_log"]) =~ "gate-marker-7"
  end

  test "a failed gate names its full log in the error and keeps the output there", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "g2", "g.txt", "g\n")

    assert {:error, e} =
             wt(manager(ctx), %{"op" => "land", "name" => "g2", "tests" => "t", "check" => "echo gate-fail-9; exit 3"})

    [_, path] = Regex.run(~r/Full gate output: (\S+)/, e)
    assert File.read!(path) =~ "gate-fail-9"

    rec = land_rec("g2")
    assert rec["state"] == "failed"
    assert rec["code"] == "tests_failed"
    assert rec["gate_log"] == path
  end

  test "land_status finds the latest land by tree name and by its land id", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "g3", "g.txt", "g\n")
    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "g3", "tests" => "t", "check" => "true"})
    id = land_rec("g3")["id"]

    assert {:ok, %{"text" => by_name}} = wt(manager(ctx), %{"op" => "land_status", "name" => "g3"})
    assert by_name =~ "landed"
    assert {:ok, %{"text" => by_id}} = wt(manager(ctx), %{"op" => "land_status", "handle" => id})
    assert by_id =~ "landed"
    assert {:error, e} = wt(manager(ctx), %{"op" => "land_status", "name" => "nope"})
    assert e =~ "no land"
  end

  test "an undelivered land result is shown on the session's next hub_worktree call, once", %{ctx: ctx, repo: repo} do
    rec =
      LandJobs.queue("t1", %{
        "name" => "ghost",
        "session" => "s1",
        "repo" => repo,
        "branch" => "polianka/wt/t1/ghost",
        "path" => tree_path(repo, "ghost"),
        "main" => "main"
      })

    LandJobs.finish(rec, "failed", %{"code" => "tests_failed", "text" => "check failed"})

    assert {:ok, %{"text" => first}} = wt(ctx, %{"op" => "list"})
    assert first =~ "[land] ghost failed: check failed"

    assert {:ok, %{"text" => second}} = wt(ctx, %{"op" => "list"})
    refute second =~ "[land] ghost"
  end

  test "a land whose wake fails is retried, and its result is delivered when a wake succeeds", %{
    root: root,
    repo: repo,
    ctx: ctx
  } do
    Polianka.Config.put_test(:land_wake_retry_ms, 20)
    tree_commit(ctx, repo, "w1", "w.txt", "w\n")

    {:ok, attempts} = Agent.start_link(fn -> 0 end)
    me = self()

    wake = fn h, r ->
      n = Agent.get_and_update(attempts, &{&1, &1 + 1})

      if n == 0 do
        {:error, "busy"}
      else
        send(me, {:wake, h, r})
        :ok
      end
    end

    bctx =
      Ctx.build("s1", "t1", repo, "manager", wt_root: root, budget_ms: 0, emit: fn _, _, _, _ -> :ok end, wake: wake)

    assert {:ok, %{"text" => pending}} = wt(bctx, %{"op" => "land", "name" => "w1", "tests" => "t", "check" => "true"})
    assert pending =~ "still running"
    assert_receive {:wake, _handle, _r}, 60_000

    TestWait.until(fn -> match?(%{"delivered" => true}, land_rec("w1")) end)
    assert Agent.get(attempts, & &1) >= 2
  end

  test "a land whose wake still fails after its fast tries is delivered when the session comes back", %{
    root: root,
    repo: repo,
    ctx: ctx
  } do
    # 2 fast tries, then the slow wake (10 x retry) keeps going: the session is back on the 4th wake
    Polianka.Config.put_test(:land_wake_tries, 2)
    Polianka.Config.put_test(:land_wake_retry_ms, 20)
    tree_commit(ctx, repo, "w2", "w2.txt", "w\n")

    {:ok, attempts} = Agent.start_link(fn -> 0 end)
    me = self()

    wake = fn h, r ->
      n = Agent.get_and_update(attempts, &{&1, &1 + 1})

      if n < 3 do
        {:error, "restarting"}
      else
        send(me, {:wake, h, r})
        :ok
      end
    end

    bctx =
      Ctx.build("s1", "t1", repo, "manager", wt_root: root, budget_ms: 0, emit: fn _, _, _, _ -> :ok end, wake: wake)

    assert {:ok, %{"text" => pending}} = wt(bctx, %{"op" => "land", "name" => "w2", "tests" => "t", "check" => "true"})
    assert pending =~ "still running"
    assert_receive {:wake, _handle, _r}, 60_000

    TestWait.until(fn -> match?(%{"delivered" => true}, land_rec("w2")) end)
    assert Agent.get(attempts, & &1) >= 4
  end

  test "a repo whose trees cannot be read is unavailable, not an empty registry", %{root: root, repo: repo} do
    assert Map.get(Trees.snapshot(Path.join(root, "missing-repo")), :unavailable) == true
    assert Trees.snapshot(Path.join(root, "missing-repo")).trees == []
    refute Map.get(Trees.snapshot(repo), :unavailable)
  end

  test "a failed registry refresh keeps the last snapshot of the repo", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "r1", "r.txt", "r\n")
    repo_p = Path.expand(repo)
    assert Polianka.Worktrees.Snapshot.get(repo_p) != nil

    away = Path.join(Path.dirname(repo), "git-away")
    File.rename!(Path.join(repo, ".git"), away)

    try do
      assert :ok == Worktrees.refresh_trees(repo)
      assert Polianka.Worktrees.Snapshot.get(repo_p) != nil
    after
      File.rename!(away, Path.join(repo, ".git"))
    end
  end

  test "a land killed mid-way by a restart ends interrupted, moves nothing, and is retried by hand", %{
    ctx: ctx,
    repo: repo,
    root: root
  } do
    tree_commit(ctx, repo, "k1", "k.txt", "k\n")
    main_before = git!(repo, ~w(rev-parse refs/heads/main))

    slow = Ctx.build("s1", "t1", repo, "manager", wt_root: root, budget_ms: 300, emit: fn _, _, _, _ -> :ok end)

    assert {:ok, %{"text" => pending}} =
             wt(slow, %{"op" => "land", "name" => "k1", "tests" => "t", "check" => "sleep 30"})

    assert pending =~ "still running"

    TestWait.until(
      fn ->
        r = land_rec("k1")
        r && r["state"] == "running" && is_binary(r["gate_log"]) && is_binary(r["tip"])
      end,
      30_000
    )

    # the land runs in the tool's budget worker: killing it is a restart of the land
    pid = land_rec("k1")["pid"] |> String.to_charlist() |> :erlang.list_to_pid()
    Process.exit(pid, :kill)
    # a restart ends the VM that held the land lock: the owner pid is gone and the queue ticket is past its stale age
    simulate_restart_lock(ctx)
    stop_supervised!(Worktrees)
    start_supervised!(Worktrees)
    # a new VM boot: the old record's boot id no longer matches
    :persistent_term.erase({LandJobs, :boot})

    assert {:ok, %{"text" => status_text}} = wt(ctx, %{"op" => "land_status", "name" => "k1"})
    assert status_text =~ "[land] k1 interrupted"

    rec = land_rec("k1")
    assert rec["state"] == "interrupted"
    assert rec["code"] == "interrupted"
    assert git!(repo, ~w(rev-parse refs/heads/main)) == main_before
    assert File.dir?(tree_path(repo, "k1"))

    assert {:ok, %{"text" => later}} = wt(ctx, %{"op" => "list"})
    refute later =~ "[land] k1"

    # the killed land's ticket stays in the land queue until it is stale (2 min), so the retry waits behind it:
    # the retry is a background land that finishes after its wake, which the test waits for
    retry = Ctx.build("s1", "t1", repo, "manager", wt_root: root, budget_ms: 300, emit: fn _, _, _, _ -> :ok end)
    assert {:ok, _} = wt(retry, %{"op" => "land", "name" => "k1", "tests" => "t", "check" => "true"})

    TestWait.until(fn -> match?(%{"state" => "landed"}, land_rec("k1")) end, 240_000, 500)
    assert git!(repo, ~w(log -1 --format=%s main)) == "add k.txt"
  end

  defp branch_of(path), do: git!(path, ~w(rev-parse --abbrev-ref HEAD))

  defp wake_ctx(root, repo, wake),
    do:
      Ctx.build("s1", "t1", repo, "build",
        wt_root: root,
        budget_ms: 0,
        emit: fn _, _, _, _ -> :ok end,
        wake: wake
      )

  defp wake_probe do
    me = self()

    fn h, r ->
      send(me, {:wake, h, r})
      :ok
    end
  end

  describe "every land and merge ends landed with a sha or failed with a reason" do
    test "a merge that conflicts fails with the conflict named, on the caller's reply and on its record", %{
      ctx: ctx,
      repo: repo
    } do
      tree_commit(ctx, repo, "cf1", "a.txt", "one\n")
      tree_commit(ctx, repo, "cf2", "a.txt", "two\n")

      assert {:error, e} = wt(ctx, %{"op" => "merge", "from" => branch_of(tree_path(repo, "cf1")), "into" => "cf2"})
      assert e =~ "conflicts"
      assert e =~ "Nothing changed"

      rec = land_rec("cf2")
      assert rec["state"] == "failed"
      assert rec["code"] == "conflict"
    end

    test "a merge that outlives its budget wakes the session with the conflict reason", %{
      root: root,
      repo: repo,
      ctx: ctx
    } do
      tree_commit(ctx, repo, "cf3", "a.txt", "three\n")
      tree_commit(ctx, repo, "cf4", "a.txt", "four\n")

      assert {:ok, %{"text" => pending}} =
               wt(wake_ctx(root, repo, wake_probe()), %{
                 "op" => "merge",
                 "from" => branch_of(tree_path(repo, "cf3")),
                 "into" => "cf4"
               })

      assert pending =~ "still running"
      assert_receive {:wake, _handle, r}, 60_000
      assert {:error, msg} = r
      assert msg =~ "conflicts"

      TestWait.until(fn -> match?(%{"delivered" => true}, land_rec("cf4")) end)
      assert land_rec("cf4")["code"] == "conflict"
    end

    test "a merge that outlives its budget wakes the session with its merged result", %{
      root: root,
      repo: repo,
      ctx: ctx
    } do
      tree_commit(ctx, repo, "mt1", "b.txt", "b\n")
      tree_commit(ctx, repo, "mt2", "c.txt", "c\n")

      assert {:ok, %{"text" => pending}} =
               wt(wake_ctx(root, repo, wake_probe()), %{
                 "op" => "merge",
                 "from" => branch_of(tree_path(repo, "mt1")),
                 "into" => "mt2"
               })

      assert pending =~ "still running"
      assert_receive {:wake, _handle, r}, 60_000
      assert {:ok, %{"text" => text}} = r
      assert text != ""

      rec = land_rec("mt2")
      assert rec["state"] == "landed"
      assert is_binary(rec["text"]) and rec["text"] != ""
    end

    test "a land whose check cannot be sandboxed fails with the reason, on the caller's reply and by wake", %{
      root: root,
      repo: repo,
      ctx: ctx
    } do
      Polianka.Config.put_test(:sandbox, true)
      on_exit(fn -> Polianka.Config.put_test(:sandbox, nil) end)

      Application.put_env(:polianka, :test_land_check_scope_of, fn _ ->
        {:ok, %{sandbox: %{access: %{"commit" => true}}, roots: []}}
      end)

      git!(repo, ~w(config polianka.landcheck true))

      tree_commit(ctx, repo, "sb1", "s.txt", "s\n")
      tree_commit(ctx, repo, "sb2", "t.txt", "t\n")

      assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "sb2", "tests" => "t"})
      assert e =~ "the land check was not run"
      assert land_rec("sb2")["code"] == "check_sandbox"

      assert {:ok, %{"text" => pending}} =
               wt(wake_ctx(root, repo, wake_probe()), %{"op" => "land", "name" => "sb1", "tests" => "t"})

      assert pending =~ "still running"
      assert_receive {:wake, _handle, r}, 60_000
      assert {:error, msg} = r
      assert msg =~ "the land check was not run"
      assert land_rec("sb1")["state"] == "failed"
    end
  end

  test "a topic host that times out or is down answers the caller with a readable reason, not a raw exit", %{ctx: ctx} do
    timed_out = Map.put(ctx, :worktree, fn _ -> exit({:timeout, {GenServer, :call, [self(), :tool, 5_000]}}) end)
    assert {:error, e} = wt(timed_out, %{"op" => "list"})
    assert e =~ "the topic host timed out before it answered"
    refute e =~ "exit:"

    down = Map.put(ctx, :worktree, fn _ -> exit(:noproc) end)
    assert {:error, e} = wt(down, %{"op" => "list"})
    assert e =~ "the topic host is not running on this edge"
  end

  defp simulate_restart_lock(ctx) do
    lock = Path.join(Polianka.Tools.Worktree.Trees.dev(ctx), ".land.lock")
    queue = lock <> ".queue"
    {dead, 0} = System.cmd("sh", ["-c", "echo $$"])
    if File.dir?(lock), do: File.write!(Path.join(lock, "owner"), String.trim(dead) <> "\n")

    old = System.os_time(:second) - 1_000

    case File.ls(queue) do
      {:ok, names} -> Enum.each(names, &File.touch!(Path.join(queue, &1), old))
      _ -> :ok
    end
  end
end
