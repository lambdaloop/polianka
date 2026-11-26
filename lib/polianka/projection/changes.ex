defmodule Polianka.Projection.Changes do
  @moduledoc """
  Which rows one event changed, for the per-topic read tables (`Polianka.Topic.Tables`).

  `apply_with_changes/2` is `Polianka.Projection.apply/2` plus the list `[{table, key, :put | :delete}]` of rows
  the reducers wrote through `Polianka.Projection.Db`. The reducers stay pure map functions: `Db` records
  `{table, key}` in `aux.__changes` while that key is present, and it is removed again before the state is returned.
  `snapshot/1` lists every row of a state (rollups and topic_ingest applied) as `{table, key, row}`.
  """
  alias Polianka.Projection
  alias Polianka.Projection.{Db, Schema}

  @type change :: {String.t(), term, :put | :delete}

  @doc "Fold `ev`; returns `{state, changes}`. A skipped event (reducer raised) changes nothing."
  @spec apply_with_changes(map, map) :: {map, [change]}
  def apply_with_changes(st, ev), do: apply_with_changes(st, ev, true)

  @doc """
  `finalize?: false` (a restore replay) leaves the rollups and topic_ingest to one `Projection.finalize/1` at the
  end: computing them after every event rescanned the topic's sessions and inbox per event (quadratic restore).
  """
  def apply_with_changes(st, ev, finalize?) do
    before = st
    st = %{st | aux: Map.put(st.aux, :__changes, [])}
    st = st |> then(&Projection.apply(&1, ev))
    st = if finalize?, do: finalize_touched(st, before), else: st
    {raw, aux} = Map.pop(st.aux, :__changes, [])
    st = %{st | aux: aux}

    {st,
     raw
     |> Enum.reverse()
     |> Enum.uniq()
     |> Enum.map(fn {t, k} -> {t, k, if(Db.exists?(st, t, k), do: :put, else: :delete)} end)}
  end

  # Incremental finalize: rollups only for topics whose sessions/inbox/topic rows changed, topic_ingest only where the
  # seq set or last event moved (advancing from the previous contiguous high). Equal to `Projection.finalize/1`.
  defp finalize_touched(st, before) do
    changed = st.aux |> Map.get(:__changes, []) |> Enum.uniq()

    st =
      changed
      |> touched_topics(before, st)
      |> Enum.filter(&(&1 != nil and Db.exists?(st, "topics", &1)))
      |> Enum.reduce(st, &Projection.rollup_topic(&2, &1))

    st.aux
    |> Enum.filter(fn {k, v} -> match?({:seqs, _}, k) and MapSet.size(v) != size(Db.aux(before, k)) end)
    |> Enum.reduce(st, fn {{:seqs, t}, _}, st ->
      Projection.ingest_topic(st, t, (Db.get(st, "topic_ingest", t) || %{})["contiguous_high"] || 0)
    end)
  end

  defp touched_topics(changed, before, st) do
    for {t, k} <- changed, t in ~w(sessions inbox_items topics), reduce: MapSet.new() do
      acc ->
        [Db.get(before, t, k), Db.get(st, t, k)]
        |> Enum.flat_map(fn r -> owners(st, t, k, r) end)
        |> Enum.reduce(acc, &MapSet.put(&2, &1))
    end
  end

  # the topics whose rollup reads this row (an inbox item also counts for its node's topic: `display_status`)
  defp owners(_st, "topics", k, _), do: [k]
  defp owners(_st, _t, _k, nil), do: []
  defp owners(st, "inbox_items", _k, r), do: [r["topic"], (Db.get(st, "sessions", r["node"]) || %{})["topic"]]
  defp owners(_st, _t, _k, r), do: [r["topic"]]

  defp size(nil), do: 0
  defp size(set), do: MapSet.size(set)

  @doc "Every row of a (finalized) state as `{table, key, row}`; `_rowid` is dropped like `Projection.rows/2`."
  @spec snapshot(map) :: [{String.t(), term, map}]
  def snapshot(st) do
    st = Projection.finalize(st)
    for t <- Schema.tables(), {k, r} <- Db.entries(st, t), do: {t, k, Map.delete(r, "_rowid")}
  end
end
