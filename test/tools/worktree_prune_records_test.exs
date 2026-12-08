defmodule Polianka.Tools.WorktreePruneRecordsTest do
  @moduledoc """
  On the topic node hub_worktree remove writes a `prune` request and the topic's prune runner removes the tree; the
  tool waits and answers from the record. A dirty tree is a failed request with the files, one tool call id is one
  request, and the hub (no prune runner) removes in the tool.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  @moduletag timeout: 300_000

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.Store
  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  @t "t1"

  setup do
    root = Path.join(System.tmp_dir!(), "wtpr_#{System.unique_integer([:positive])}") |> Path.expand()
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

    me = self()
    emit = fn type, _node, payload, _text -> send(me, {:emit, type, payload}) && :ok end
    ctx = Ctx.build("s1", @t, repo, "manager", wt_root: root, budget_ms: 120_000, emit: emit)

    store = start_store(:event_store)
    Application.put_env(:polianka, :test_prune_records_store, fn @t -> store end)
    on_exit(fn -> Application.delete_env(:polianka, :test_prune_records_store) end)

    start_runner(store,
      reconciler: Polianka.Records.Requests.Prune,
      kinds: ["prune"],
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
  defp prunes(s), do: Store.list(s, kinds: ["prune"], half: "request")

  test "the runner removes the tree; a dirty tree is a failed request with the files", %{ctx: ctx, repo: repo, store: s} do
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => "p1"})
    path = Path.join([repo, "dev", "worktrees", "p1"])
    File.write!(Path.join(path, "z"), "z")

    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "remove", "name" => "p1"})
    assert t =~ "uncommitted work"
    assert [%{state: "failed"} = r] = prunes(s)
    assert r.data["result"]["files"] == ["z"]
    assert File.dir?(path)

    File.rm!(Path.join(path, "z"))
    assert {:ok, %{"text" => t2}} = wt(ctx, %{"op" => "remove", "name" => "p1"})
    assert t2 =~ "removed (branch deleted)"
    refute File.exists?(path)
    assert [_, _] = prunes(s)
    assert Enum.any?(prunes(s), &(&1.state == "done" and &1.data["result"]["removed"] == true))
    assert_received {:emit, "worktree.changed", %{"name" => "p1", "op" => "removed", "branch_deleted" => true}}
  end

  test "one tool call id is one request", %{ctx: ctx, repo: repo, store: s} do
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => "p2"})
    ctx = Map.put(ctx, :call_id, "call-7")
    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "remove", "name" => "p2"})
    assert t =~ "removed"
    assert [%{id: "t1:p2:call-7", state: "done"}] = prunes(s)
    refute File.exists?(Path.join([repo, "dev", "worktrees", "p2"]))
  end

  test "without a topic store (the hub) the tool removes in place", %{ctx: ctx, repo: repo, store: s} do
    Application.put_env(:polianka, :test_prune_records_store, fn _ -> nil end)
    {:ok, _} = wt(ctx, %{"op" => "create", "name" => "p3"})
    assert {:ok, %{"text" => t}} = wt(ctx, %{"op" => "remove", "name" => "p3"})
    assert t =~ "removed"
    assert prunes(s) == []
    refute File.exists?(Path.join([repo, "dev", "worktrees", "p3"]))
  end
end
