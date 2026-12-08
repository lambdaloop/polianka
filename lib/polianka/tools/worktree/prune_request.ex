defmodule Polianka.Tools.Worktree.PruneRequest do
  @moduledoc """
  The records path of `hub_worktree remove` (rule 7: request before action). On the topic node, which runs the
  topic's `prune` runner, the tool writes one `prune` request per ask (`Polianka.Records.Requests.Prune`) and waits;
  the runner removes the tree. The id is the tool call's id when the context has one, so a repeated delivery of the
  same call is the same request. Anywhere else (the hub has no prune runner) it returns `:direct` and the tool
  removes in place. A request that cannot be written fails the tool loudly.

  Called outside any shared GenServer: it runs in the tool's budget worker.
  """

  require Logger

  alias Polianka.Records.Requests
  alias Polianka.Records.Requests.Prune
  alias Polianka.Tools.Worktree.{LandRequest, Trees, Util}

  @kind "prune"
  # a remove reads `git status` and moves the tree; the old path blocked the tool as long
  @wait_ms 5 * 60 * 1000
  @ctx_keys ~w(cwd role wt_root project_roots)a

  @doc """
  `:direct`, `{:ok, result}` (the remove's map with atom keys, as `Lifecycle.remove/6` returns it) or
  `{:pending, reply}` when the request is not final after the wait.
  """
  def remove(ctx, w, node, reason) do
    case store_for(ctx[:topic]) do
      nil -> :direct
      store -> submit(ctx, store, w, node, reason)
    end
  end

  defp submit(ctx, store, w, node, reason) do
    id = request_id(ctx, w["name"])

    data = %{
      "session" => ctx[:session_id],
      "node" => node,
      "reason" => reason,
      "ctx" => for(k <- @ctx_keys, v = ctx[k], v != nil, into: %{}, do: {to_string(k), v})
    }

    case Prune.submit(store, "session:#{ctx[:session_id]}", ctx.topic, w["name"], data, id: id) do
      {:ok, _rec} ->
        Logger.info("remove #{w["name"]}: request prune:#{id} written, waiting")
        answer(ctx, store, w, node, id, Requests.wait(store, @kind, id, @wait_ms))

      other ->
        Logger.warning("remove #{w["name"]}: request prune:#{id} not written: #{inspect(other)}")
        Util.fail("prune_failed", "remove #{w["name"]}: request not written (#{inspect(other)})")
    end
  end

  defp request_id(ctx, name) do
    case ctx[:call_id] do
      c when is_binary(c) and c != "" -> "#{ctx.topic}:#{name}:#{c}"
      _ -> "#{ctx.topic}:#{name}:#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"
    end
  end

  defp answer(ctx, _store, w, node, id, %{state: st} = r) when st in ["done", "failed"] do
    res = r.data["result"] || %{}
    Logger.info("remove #{w["name"]}: request prune:#{id} #{st}: #{r.reason}")

    if res["removed"] == true do
      dirty = res["dirty"] == true

      Trees.emit(
        ctx,
        node || w["owner"],
        Trees.payload(w, "removed", %{"dirty" => dirty, "branch_deleted" => res["branch_deleted"] == true}),
        "worktree #{w["name"]} removed#{if dirty, do: " (uncommitted work discarded)", else: ""}"
      )
    end

    cond do
      res == %{} -> Util.fail("prune_failed", "remove #{w["name"]} failed: #{r.reason} (request prune:#{id})")
      res["gone"] == true -> {:ok, %{removed: true, branch_deleted: false, dirty: false}}
      true -> {:ok, Map.new(res, fn {k, v} -> {String.to_existing_atom(k), v} end)}
    end
  end

  defp answer(_ctx, _store, w, _node, id, %{state: "cancelled"} = r),
    do: Util.fail("prune_failed", "remove #{w["name"]} cancelled: #{r.reason} (request prune:#{id})")

  # the tool stops waiting: the end still reaches the session as a wake (recs.qnt pruneEnd)
  defp answer(ctx, store, w, _node, id, r) do
    Logger.warning("remove #{w["name"]}: request prune:#{id} not final after the wait, waking the session at its end")
    wake = Requests.wake_when_final(store, "session:#{ctx[:session_id]}", {@kind, id}, ctx.topic, ctx[:session_id])

    if match?({:error, _}, wake),
      do: Logger.warning("remove #{w["name"]}: wake for prune:#{id} not written: #{inspect(wake)}")

    {:pending, Requests.reply(r) || %{id: id, kind: @kind, state: "missing"}}
  end

  @doc "The topic's records store when this node runs its prune runner, else nil."
  def store_for(topic) do
    case Polianka.Config.get(:test_prune_records_store) do
      f when is_function(f, 1) -> f.(topic)
      _ -> LandRequest.store_for(topic)
    end
  end
end
