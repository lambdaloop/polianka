defmodule Polianka.TopicLink.Replica do
  @moduledoc """
  The hub's copy of a node-owned topic: applies `events` frames of a topic node to the hub store, keeping the
  node's own `seq` (`EventStore.append_raw/5`, which never renumbers).

  The position of a topic's replica is its last seq in the hub store: the hub appends nothing of its own to a
  topic whose owner is the topic node, and `append_raw` refuses a seq that is not above the last one, so the log
  is its own position and cannot drift from a counter. A migrated topic already holds its events with the same
  seq (B2 export keeps seq), so its replica starts where the hub's history ends.

  Rules, as in `Polianka.EdgeLink.Core`: events at or below the position are duplicates and are re-acked, a frame
  that starts above `position + 1` is a gap (nothing is applied, the reply is the position so the node resends from
  there), and the Topic.Server of the topic catches up on its own when events appear in the store.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader

  @timeout 60_000

  @doc "Last seq of `topic` in the hub store, or `{:error, reason}`."
  @spec position(term, String.t()) :: non_neg_integer | {:error, term}
  def position(store, topic) do
    case Reader.last_seq(store, topic) do
      n when is_integer(n) -> n
      e -> {:error, e}
    end
  end

  @doc """
  Apply `events` (maps with `"seq"`) of `topic`. `{:ok, position, applied}` once the contiguous run above the
  position is stored (an empty run is a duplicate frame: nothing applied), `{:gap, position}` when the first new
  event is not `position + 1`, `{:error, reason}` otherwise.
  """
  @spec apply(term, String.t(), [map]) ::
          {:ok, non_neg_integer, non_neg_integer} | {:gap, non_neg_integer} | {:error, term}
  def apply(store, topic, events) when is_list(events) do
    with pos when is_integer(pos) <- position(store, topic),
         :ok <- same_topic(events, topic) do
      fresh = events |> Enum.filter(&(is_integer(&1["seq"]) and &1["seq"] > pos)) |> Enum.sort_by(& &1["seq"])

      case {fresh, run(fresh, pos + 1)} do
        {[], _} -> {:ok, pos, 0}
        {_, []} -> {:gap, pos}
        {_, run} -> write(store, topic, run)
      end
    end
  end

  defp same_topic(events, topic) do
    if Enum.all?(events, &(is_map(&1) and (&1["topic"] == nil or &1["topic"] == topic))),
      do: :ok,
      else: {:error, :wrong_topic}
  end

  defp run(events, next),
    do: Enum.take_while(Enum.with_index(events, next), fn {e, n} -> e["seq"] == n end) |> Enum.map(&elem(&1, 0))

  defp write(store, topic, run) do
    evs = Enum.map(run, &(&1 |> Map.drop(["rowid", "enc"]) |> Map.put("topic", topic)))

    case EventStore.append_raw(store, evs, [], @timeout) do
      {:ok, _} -> {:ok, List.last(run)["seq"], length(run)}
      {:error, _} = e -> e
      other -> {:error, other}
    end
  end
end
