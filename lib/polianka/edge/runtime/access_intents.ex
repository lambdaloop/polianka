defmodule Polianka.Edge.Runtime.AccessIntents do
  @moduledoc """
  The durable record of an answered access or action card, from the answer until the grant is bound.

  Every route that turns an answer into a grant (the manager's allow, the web Allow, Lili's answer) ends in
  `Answers.answer_ask/3`. It writes the intent here before delivering. The intent has one state:

    * `"pending"`: recorded, the topic's root has not taken the answer yet
    * `"delivered"`: the root took it, the grant is not applied yet
    * `"applied"`: the access change was applied to the session row
    * `"failed"`: it was not applied (`"error"` says why)

  `settle/2` is the only way to a final state and the first settle wins. A topic edge replays the unsettled intents
  when it starts or its jcode attaches (`Answers.replay_intents/1`), so an answer given while the topic is detached, or
  while the edge restarts, is applied later instead of being lost with a process mailbox. One row per card id in
  edge_state.db (`Polianka.Persist` kind `:access_intents`). Settled rows are kept for a day for the access timeline.
  """
  alias Polianka.Persist
  require Logger

  @keep_s 86_400

  @doc "The persist key of the store (a file path, like every Persist kind)."
  def file do
    dir = Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka")
    Path.join(dir, "access_intents.json")
  end

  @doc "Write the intent of the card named by its ask id; `:ok` or `{:error, reason}` (logged, never raised)."
  def record(%{"ask" => %{"id" => id}} = intent) when is_binary(id) do
    now = System.os_time(:second)

    update(fn m ->
      Map.put(m, id, intent |> Map.put_new("at", now) |> Map.put("state", "pending"))
    end)
  end

  def record(_), do: {:error, :no_ask_id}

  @doc "The root took the answer: the intent waits for its grant to be applied."
  def delivered(id) when is_binary(id), do: transition(id, fn row -> row["state"] in [nil, "pending"] end, "delivered")
  def delivered(_), do: :ok

  @doc "Final state of the intent of card `id`: `:applied` or `{:failed, reason}`. The first final state wins."
  def settle(id, :applied) when is_binary(id), do: transition(id, &unsettled?/1, "applied")

  def settle(id, {:failed, reason}) when is_binary(id),
    do: transition(id, &unsettled?/1, "failed", %{"error" => to_string(reason)})

  def settle(_, _), do: :ok

  @doc "The state of the intent of card `id`: pending, delivered, applied or failed (as a string), or nil."
  def state(id) do
    case get(id) do
      nil -> nil
      row -> row["state"] || "pending"
    end
  end

  @doc "The stored intent of card `id`, or nil."
  def get(id), do: Map.get(Persist.get(:access_intents, file()), id)

  @doc "Remember that the wake for a stale intent was sent, so it is sent once."
  def mark_woken(id, at) when is_binary(id) do
    update(fn m -> if Map.has_key?(m, id), do: Map.update!(m, id, &Map.put(&1, "woken_at", at)), else: m end)
  end

  @doc "Intents not settled yet for `topic`, oldest first."
  def pending(topic) do
    :access_intents
    |> Persist.get(file())
    |> Map.values()
    |> Enum.filter(&(&1["topic"] == topic and unsettled?(&1)))
    |> Enum.sort_by(&(&1["at"] || 0))
  end

  defp unsettled?(row), do: (row["state"] || "pending") in ["pending", "delivered"]

  defp transition(id, allowed?, state, extra \\ %{}) do
    now = System.os_time(:second)

    update(fn m ->
      case m do
        %{^id => row} ->
          if allowed?.(row), do: Map.put(m, id, moved(row, state, extra, now)), else: m

        _ ->
          m
      end
    end)
  end

  defp moved(row, state, extra, now) do
    new = row |> Map.put("state", state) |> Map.merge(extra)
    if state in ["applied", "failed"], do: Map.put(new, "settled_at", now), else: new
  end

  defp prune(m) do
    cutoff = System.os_time(:second) - @keep_s
    Map.reject(m, fn {_, r} -> not unsettled?(r) and (r["settled_at"] || 0) < cutoff end)
  end

  defp update(fun) do
    f = file()

    :global.trans({{__MODULE__, f}, self()}, fn ->
      case Persist.get_checked(:access_intents, f) do
        {:ok, m} when is_map(m) ->
          case Persist.put(:access_intents, f, m |> fun.() |> prune()) do
            :ok ->
              :ok

            {:error, e} = err ->
              Logger.error("access intents: write failed: #{inspect(e)}")
              err
          end

        {:error, e} = err ->
          Logger.error("access intents: read failed, nothing written: #{inspect(e)}")
          err
      end
    end)
  end
end
