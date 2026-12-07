defmodule Polianka.Tools.WorktreeLandRecordsTest do
  @moduledoc """
  With the topic's `land` switch "new" (shared-edits entry E), hub_worktree land writes a `land` request and the
  topic's land runner merges it; the tool waits and answers from the record. "old" lands in the tool as before, and
  a records store that cannot be written falls back to the old path.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  @moduletag timeout: 300_000

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Store, Switch}
  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  @t "t1"

  setup do
    root = Path.join(System.tmp_dir!(), "wtlr_#{System.unique_integer([:positive])}") |> Path.expand()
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

    ctx =
      Ctx.build("s1", @t, repo, "manager", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)

    Application.put_env(:polianka, :test_land_check_scope_of, fn _ -> {:ok, %{sandbox: nil, roots: []}} end)
    on_exit(fn -> Application.delete_env(:polianka, :test_land_check_scope_of) end)

    store = start_store(:event_store)
    Application.put_env(:polianka, :test_land_records_store, fn @t -> store end)
    on_exit(fn -> Application.delete_env(:polianka, :test_land_records_store) end)

    start_runner(store,
      reconciler: Polianka.Records.Requests.Land,
      kinds: ["land"],
      state: %{store: store},
      owner: "node:" <> @t
    )

    {:ok, repo: repo, ctx: ctx, store: store}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [])
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  defp tree_commit(ctx, repo, name) do
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => name})
    path = Path.join([repo, "dev", "worktrees", name])
    File.write!(Path.join(path, name <> ".txt"), "x\n")
    git!(path, ["add", name <> ".txt"])
    git!(path, ["commit", "-q", "-m", "add " <> name])
    path
  end

  defp lands(s), do: Store.list(s, kinds: ["land"], half: "request")

  defp land(ctx, name), do: wt(ctx, %{"op" => "land", "name" => name, "tests" => "t", "check" => "true"})

  test "new: the land goes through a land request, the runner merges and removes, the tool answers from it",
       %{ctx: ctx, repo: repo, store: s} do
    {:ok, _} = Switch.set(s, "lili", "land", @t, "new")
    path = tree_commit(ctx, repo, "nr1")

    assert {:ok, %{"text" => text}} = land(ctx, "nr1")
    assert text =~ "Landed nr1 on main"

    assert [r] = lands(s)
    assert r.state == "done" and r.data["result"]["removed"] == true and r.data["name"] == "nr1"
    assert git!(repo, ~w(log -1 --format=%s main)) == "add nr1"
    assert r.data["result"]["sha"] == git!(repo, ~w(rev-parse main))
    assert text =~ String.slice(r.data["result"]["sha"], 0, 10)
    refute File.dir?(path)
  end

  test "new: a failed land is a failed request and a tool error", %{ctx: ctx, repo: repo, store: s} do
    {:ok, _} = Switch.set(s, "lili", "land", @t, "new")
    tree_commit(ctx, repo, "nr2")
    before = git!(repo, ~w(rev-parse main))

    assert {:error, e} = wt(ctx, %{"op" => "land", "name" => "nr2", "tests" => "t", "check" => "false"})
    assert e =~ "land_failed" and e =~ "nr2"
    assert git!(repo, ~w(rev-parse main)) == before
    assert [%{state: "failed"}] = lands(s)
  end

  test "old: lands in the tool and writes no request", %{ctx: ctx, repo: repo, store: s} do
    tree_commit(ctx, repo, "or1")

    assert {:ok, _} = land(ctx, "or1")
    assert lands(s) == []
    assert git!(repo, ~w(log -1 --format=%s main)) == "add or1"
  end

  test "new, but the records store cannot be read: logs and lands on the old path", %{ctx: ctx, repo: repo} do
    Application.put_env(:polianka, :test_land_records_store, fn _ -> :no_such_store end)
    tree_commit(ctx, repo, "fb1")

    log = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = land(ctx, "fb1") end)
    assert log =~ "landing on the old path"
    assert git!(repo, ~w(log -1 --format=%s main)) == "add fb1"
  end
end
