defmodule Polianka.Records.Requests.Prune do
  @moduledoc """
  Owner reconciler for `prune` requests (properties OneRunEach, PruneDone). The id is `"<topic>:<tree>"`, so a
  second ask for the same tree is the same request (same writer: no-op). The disk is checked first: a tree that is
  already gone ends `done` "already removed" without a second run, also after a crash between the remove and the
  write. Does nothing while the `prune` switch for the topic is not `"new"`.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Record, Requests}

  @kind "prune"

  def kind, do: @kind
  def id(topic, tree), do: topic <> ":" <> tree

  def submit(store, writer, topic, tree, data \\ %{}, opts \\ []) do
    data = Map.merge(%{"name" => tree, "topic" => topic}, Map.new(data, fn {k, v} -> {to_string(k), v} end))
    Requests.submit(store, writer, @kind, id(topic, tree), Keyword.merge([topic: topic, data: data], opts))
  end

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%Record{data: d} = r, _actual, state) do
    fx = Requests.fx(state, __MODULE__.World)

    cond do
      not Requests.acting?(state, @kind, r.topic) ->
        :unchanged

      fx.gone?(d) ->
        {:advance, "done", "already removed", %{"result" => %{"removed" => false}}}

      true ->
        case fx.remove(d) do
          :ok -> {:advance, "done", "removed", %{"result" => %{"removed" => true}}}
          {:error, why} -> {:error, "prune failed: " <> to_string(why)}
        end
    end
  end
end

defmodule Polianka.Records.Requests.Prune.World do
  @moduledoc "Real effects of a prune: the tree directory check and `Lifecycle.remove/6`."

  @doc "True only when the tree's path is known and gone from disk; with no path the remove decides."
  def gone?(%{"path" => p}) when is_binary(p) and p != "", do: not File.dir?(p)
  def gone?(_d), do: false

  def remove(d) do
    ctx = %{topic: d["topic"], session_id: d["session"]}

    case Polianka.Tools.Worktree.Lifecycle.remove(ctx, d["name"], d["force"] == true, d["node"], "pruned", nil) do
      %{removed: true} -> :ok
      %{delete_error: why} -> {:error, to_string(why)}
      %{dirty: true} -> {:error, "worktree has uncommitted files"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why)}"}
  end
end
