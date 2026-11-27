defmodule Polianka.Topic.Append do
  @moduledoc "The store call behind `Topic.Server`'s append, and the shape of an event once it has a seq."

  @doc "A zero-arity commit for the events (and the entity rows that go in the same transaction)."
  @spec commit(map(), [map()], [term()]) :: (-> term())
  def commit(st, events, []), do: fn -> st.store.append(st.store_name, st.topic, events, 10_000) end

  def commit(st, events, rows),
    do: fn -> st.store.append_with_entities(st.store_name, st.topic, events, rows, 10_000) end

  @doc "The events that are new to the topic (an idempotent re-append returns already-assigned seqs, a deduped status has none), with their seqs."
  @spec fresh(map(), [map()], [integer() | :deduped]) :: [map()]
  def fresh(st, events, seqs),
    do:
      tap(events, &Polianka.Latency.mark(:commit, &1))
      |> Enum.zip(seqs)
      |> Enum.filter(fn {_, seq} -> is_integer(seq) and seq > st.seq end)
      |> Enum.map(fn {e, seq} -> stored(st, e, seq) end)

  @doc "The event with the seq the store gave it, its topic and its received_at."
  @spec stored(map(), map(), integer()) :: map()
  def stored(st, e, seq),
    do: e |> Map.put("seq", seq) |> Map.put_new("topic", st.topic) |> Map.put_new("received_at", e["ts"])
end
