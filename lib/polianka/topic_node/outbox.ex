defmodule Polianka.TopicNode.Outbox do
  @moduledoc """
  The node's durable queue of frames that are not events. The events themselves need no queue: the tail of
  `topic.db` past `hub_acked_seq` is the outbox. What is left are the frames that exist only on the link:
  `topic_register` (queued first, so a topic created offline reaches the hub), `cmd_result` and the
  `inbox_seen` mark.

  The queue is a JSON list in the `meta` row `link_outbox` of the topic's own `topic.db` (no extra table: the
  schema stays at version 1). Every frame has an `id`; `push/3` ignores an id that is queued already, `ack/3`
  drops the ids the hub acknowledged, `pending/1` returns them in the order they were queued so a reconnect
  replays them in order. `done` remembers (bounded, `@memo`) the ids of commands already answered, so a command
  the hub sends twice is answered from the stored result and never applied twice.

  One process (the `Link`) owns the writes; there is no locking here.
  """
  alias Polianka.EventStore

  @queue "link_outbox"
  @done "link_done"
  @memo 500
  @max_queue 5_000

  @doc "Queue `frame` (a map with an `\"id\"`). `false` when the id is queued already."
  @spec push(term, map) :: boolean
  def push(store, %{"id" => id} = frame) do
    q = list(store, @queue)

    if Enum.any?(q, &(&1["id"] == id)) do
      false
    else
      q = Enum.take(q ++ [frame], -@max_queue)
      put(store, @queue, q)
      true
    end
  end

  @doc "Queued frames, oldest first."
  @spec pending(term) :: [map]
  def pending(store), do: list(store, @queue)

  @doc "Drop the frames whose ids the hub acknowledged."
  @spec ack(term, [String.t()]) :: :ok
  def ack(_store, []), do: :ok

  def ack(store, ids) do
    ids = MapSet.new(ids)

    case list(store, @queue) do
      [] -> :ok
      q -> put(store, @queue, Enum.reject(q, &MapSet.member?(ids, &1["id"])))
    end
  end

  @doc "Remember that command `cmd_id` was answered with `result_frame` (kept for a repeat)."
  @spec mark_done(term, String.t(), map) :: :ok
  def mark_done(store, cmd_id, result_frame) do
    done = list(store, @done)
    done = Enum.reject(done, &(&1["cmd_id"] == cmd_id)) ++ [%{"cmd_id" => cmd_id, "frame" => result_frame}]
    put(store, @done, Enum.take(done, -@memo))
  end

  @doc "The stored result frame of an answered command, or nil."
  @spec done(term, String.t()) :: map | nil
  def done(store, cmd_id) do
    case Enum.find(list(store, @done), &(&1["cmd_id"] == cmd_id)) do
      %{"frame" => f} -> f
      nil -> nil
    end
  end

  defp list(store, key) do
    case EventStore.meta_get(store, key) do
      {:ok, text} when is_binary(text) -> decode(text)
      _ -> []
    end
  end

  defp decode(text) do
    case JSON.decode(text) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp put(store, key, list), do: EventStore.meta_put(store, key, JSON.encode!(list))
end
