defmodule Polianka.Tools.WorktreeLandJobsRowTest do
  @moduledoc """
  A running land is a row in its session's Jobs list: `queued`, then its stage (`check`, `lint`, `tests`, `merge`),
  and the row leaves the list once the land ends (landed, failed or interrupted). Every write of the land record
  publishes the row: a hot reload (the land process keeps running) keeps it, and a land whose process is gone (a
  restart) is cleared by the boot sweep.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Tools.Worktree.LandJobs
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees

  setup do
    root = Path.join(System.tmp_dir!(), "wtjr_#{System.unique_integer([:positive])}") |> Path.expand()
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
    me = self()
    Application.put_env(:polianka, :test_broker_publish, fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_land_check_scope_of)
      Application.delete_env(:polianka, :test_broker_publish)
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

  defp tree_commit(ctx, repo, name) do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => name})
    path = tree_path(repo, name)
    File.write!(Path.join(path, "#{name}.txt"), "#{name}\n")
    git!(path, ["add", "#{name}.txt"])
    git!(path, ["commit", "-q", "-m", "add #{name}"])
    path
  end

  defp attrs(repo, name) do
    %{
      "name" => name,
      "session" => "s1",
      "repo" => repo,
      "branch" => "polianka/wt/t1/#{name}",
      "path" => tree_path(repo, name),
      "main" => "main"
    }
  end

  defp land_rec(name) do
    LandJobs.list("t1") |> Enum.filter(&(&1["name"] == name)) |> Enum.max_by(& &1["queued_at"], fn -> nil end)
  end

  # the land rows published to session s1 since the last call, in publish order
  defp published_rows(acc \\ []) do
    receive do
      {:pub, "s1", "t1", %{"type" => "subagent.updated", "payload" => %{"kind" => "land"} = p}} ->
        published_rows([p | acc])

      {:pub, _, _, _} ->
        published_rows(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp rows_of(rows, rec), do: Enum.filter(rows, &(&1["id"] == "land:" <> rec["id"]))

  test "queueing a land publishes a live row for its session", %{repo: repo} do
    rec = LandJobs.queue("t1", attrs(repo, "q1"))

    assert_receive {:pub, "s1", "t1", %{"type" => "subagent.updated", "payload" => p}}
    assert p["node"] == "s1"
    assert p["id"] == "land:" <> rec["id"]
    assert p["kind"] == "land"
    assert p["name"] == "land q1"
    assert p["status"] == "running"
    assert p["last_line"] == "queued"
    assert p["deleted"] == false
  end

  test "a land with a check goes through its stages and its row is removed when it lands", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "st1")
    check = "echo '== lint'; echo '== select tests'; echo '== tests'; true"

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "st1", "tests" => "t", "check" => check})

    rec = land_rec("st1")
    own = rows_of(published_rows(), rec)
    assert Enum.dedup(Enum.map(own, & &1["last_line"])) == ["queued", "check", "lint", "tests", "merge"]

    last = List.last(own)
    assert last["deleted"] == true
    assert last["status"] == "done"
    assert rec["state"] == "landed"
  end

  test "a failed check removes the row, showing the stage it failed in", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "bad1")
    check = "echo '== lint'; echo lint-broke; exit 2"

    assert {:error, _} = wt(manager(ctx), %{"op" => "land", "name" => "bad1", "tests" => "t", "check" => check})

    rec = land_rec("bad1")
    own = rows_of(published_rows(), rec)
    assert Enum.dedup(Enum.map(own, & &1["last_line"])) == ["queued", "check", "lint"]

    last = List.last(own)
    assert last["deleted"] == true
    assert last["status"] == "done"
    assert rec["state"] == "failed"
  end

  test "a land with no check goes straight to the merge stage", %{ctx: ctx, repo: repo} do
    tree_commit(ctx, repo, "nc1")

    assert {:ok, _} = wt(manager(ctx), %{"op" => "land", "name" => "nc1", "tests" => "t"})

    rec = land_rec("nc1")
    own = rows_of(published_rows(), rec)
    assert Enum.dedup(Enum.map(own, & &1["last_line"])) == ["queued", "merge"]
    assert List.last(own)["deleted"] == true
    assert rec["state"] == "landed"
  end

  test "a land whose process keeps running through a hot reload keeps its row", %{repo: repo} do
    rec = LandJobs.queue("t1", attrs(repo, "hr1"))
    parent = self()

    land =
      spawn(fn ->
        LandJobs.running(rec, 0)
        send(parent, :running)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :running
    published_rows()

    # a hot reload reloads code in the live VM: the land process and its boot id are unchanged
    assert :ok = LandJobs.recover("t1")
    assert LandJobs.get("t1", rec["id"])["state"] == "running"
    assert published_rows() == []

    send(land, :stop)
  end

  test "a land whose process is gone is cleared as interrupted by the boot sweep", %{repo: repo} do
    rec = LandJobs.queue("t1", attrs(repo, "ir1"))
    parent = self()

    {_pid, ref} =
      spawn_monitor(fn ->
        LandJobs.running(rec, 0)
        send(parent, :running)
      end)

    assert_receive :running
    assert_receive {:DOWN, ^ref, :process, _, _}
    published_rows()

    assert :ok = LandJobs.sweep_boot()

    stored = LandJobs.get("t1", rec["id"])
    assert stored["state"] == "interrupted"
    assert stored["code"] == "interrupted"

    last = published_rows() |> rows_of(rec) |> List.last()
    assert last["deleted"] == true
    assert last["status"] == "done"
  end

  test "the stage markers of a check's output name the stage of the row" do
    assert LandJobs.line_stage("== lint") == "lint"
    assert LandJobs.line_stage("== select tests") == "tests"
    assert LandJobs.line_stage("== tests") == "tests"
    assert LandJobs.line_stage("== lint: 3 s, exit 0") == nil
    assert LandJobs.line_stage("== tests: none affected by this diff") == nil
    assert LandJobs.line_stage("lint") == nil
  end

  test "a check's output reaches its stage callback line by line", %{root: root} do
    me = self()

    assert :ok = Util.run_check("echo one; echo two", root, 10_000, nil, fn line -> send(me, {:line, line}) end)

    assert_received {:line, "one"}
    assert_received {:line, "two"}
  end
end
