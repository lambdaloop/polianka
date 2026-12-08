defmodule Polianka.Records.Requests.Prune do
  @moduledoc """
  Owner reconciler for `prune` requests (properties OneRunEach, PruneDone): `hub_worktree remove` writes one per ask
  (`Polianka.Tools.Worktree.PruneRequest`) and this reconciler, on the topic node, is the one that removes the tree.

  The id is the ask's identity (default `"<topic>:<tree>"`; the tool passes one per call), so a repeated write of
  the same ask is the same request and the remove runs once. The disk is checked first: a tree that is already gone
  ends `done` "already removed" without a second run, also after a crash between the remove and the write. A tree
  with uncommitted files, or one whose delete failed, ends `failed` with the remove's result (never retried: the
  tool's old answer); an exception is `failed` too.

  Data: `"name"`, `"topic"`, optional `"path"`, `"node"`, `"session"`, `"manager"` (woken at the end, done or
  failed), `"force"`, `"reason"` and `"ctx"` (the
  tool context's plain fields, `Polianka.Tools.Worktree.PruneRequest`). Result (`data["result"]`): the remove's
  map with string keys (`"removed"`, `"branch_deleted"`, `"dirty"`, `"files"`, `"delete_error"`).
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Reconciler, Record, Requests}

  @kind "prune"

  def kind, do: @kind
  def id(topic, tree), do: topic <> ":" <> tree

  @doc "Write the request; `opts[:id]` is the ask's identity (default `id(topic, tree)`)."
  def submit(store, writer, topic, tree, data \\ %{}, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :id, id(topic, tree))
    data = Map.merge(%{"name" => tree, "topic" => topic}, Map.new(data, fn {k, v} -> {to_string(k), v} end))
    Requests.submit(store, writer, @kind, id, Keyword.merge([topic: topic, data: data], opts))
  end

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%Record{data: d}, _actual, state) do
    fx = Requests.fx(state, __MODULE__.World)

    if fx.gone?(d) do
      {:advance, "done", "already removed", %{"result" => %{"removed" => false, "gone" => true}}}
    else
      case fx.remove(d) do
        {:ok, res} -> {:advance, "done", "removed", %{"result" => res}}
        {:refused, why, res} -> {:advance, "failed", why, %{"result" => res}}
        {:error, why} -> {:error, "prune failed: " <> to_string(why)}
      end
    end
  end

  # recs.qnt pruneEnd: the end wakes the manager, failure included (`Requests.wake_manager/3`)
  @impl true
  def finish(item, result, ctx) do
    res = Reconciler.write_result(item, result, ctx)

    with {:ok, %Record{} = r} <- res, true <- Record.final?(r), do: Requests.wake_manager(ctx.store, ctx.writer, r)

    res
  end
end

defmodule Polianka.Records.Requests.Prune.World do
  @moduledoc "Real effects of a prune: the tree directory check and `Lifecycle.remove/6`."

  alias Polianka.Tools.Worktree.Lifecycle

  # the tool context fields a request carries (`Polianka.Tools.Worktree.PruneRequest`)
  @ctx_keys %{"cwd" => :cwd, "role" => :role, "wt_root" => :wt_root, "project_roots" => :project_roots}

  @doc "True only when the tree's path is known and gone from disk; with no path the remove decides."
  def gone?(%{"path" => p}) when is_binary(p) and p != "", do: not File.dir?(p)
  def gone?(_d), do: false

  @doc "`{:ok, result}` removed, `{:refused, why, result}` dirty or delete failed, `{:error, why}` it raised."
  def remove(d) do
    ctx = Map.merge(%{topic: d["topic"], session_id: d["session"]}, ctx_of(d["ctx"] || %{}))
    r = Lifecycle.remove(ctx, d["name"], d["force"] == true, d["node"], d["reason"] || "pruned", nil)
    res = Map.new(r, fn {k, v} -> {to_string(k), v} end)

    cond do
      r[:removed] -> {:ok, res}
      r[:delete_error] -> {:refused, "delete failed: #{r[:delete_error]}", res}
      true -> {:refused, "worktree has uncommitted files", res}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why)}"}
  end

  defp ctx_of(m), do: for({k, v} <- m, a = @ctx_keys[k], into: %{}, do: {a, v})
end
