defmodule Polianka.Edge.Runtime.AccessIntents do
  @moduledoc """
  The durable record of an answered access or action card whose grant has not been handed to the topic's root yet.

  Every route that turns an answer into a grant (the manager's allow, the web Allow, Lili's answer) ends in
  `Answers.answer_ask/3`. It writes the intent here before delivering and deletes it once the root took it;
  a topic edge replays what is left when it starts or its jcode attaches (`Answers.replay_intents/1`). So an answer
  given while the topic is detached, or while the edge restarts, is applied later instead of being lost with a
  process mailbox. One row per card id in edge_state.db (`Polianka.Persist` kind `:access_intents`).
  """
  alias Polianka.Persist
  require Logger

  @doc "The persist key of the store (a file path, like every Persist kind)."
  def file do
    dir = Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka")
    Path.join(dir, "access_intents.json")
  end

  @doc "Write the intent of the card named by its ask id; `:ok` or `{:error, reason}` (logged, never raised)."
  def record(%{"ask" => %{"id" => id}} = intent) when is_binary(id) do
    update(fn m -> Map.put(m, id, Map.put_new(intent, "at", System.os_time(:second))) end)
  end

  def record(_), do: {:error, :no_ask_id}

  @doc "The root took the answer: forget the intent."
  def done(id) when is_binary(id), do: update(&Map.delete(&1, id))
  def done(_), do: :ok

  @doc "Remember that the wake for a stale intent was sent, so it is sent once."
  def mark_woken(id, at) when is_binary(id) do
    update(fn m -> if Map.has_key?(m, id), do: Map.update!(m, id, &Map.put(&1, "woken_at", at)), else: m end)
  end

  @doc "Intents not handed over yet for `topic`, oldest first."
  def pending(topic) do
    :access_intents
    |> Persist.get(file())
    |> Map.values()
    |> Enum.filter(&(&1["topic"] == topic))
    |> Enum.sort_by(&(&1["at"] || 0))
  end

  defp update(fun) do
    f = file()

    :global.trans({{__MODULE__, f}, self()}, fn ->
      case Persist.get_checked(:access_intents, f) do
        {:ok, m} when is_map(m) ->
          case Persist.put(:access_intents, f, fun.(m)) do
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
