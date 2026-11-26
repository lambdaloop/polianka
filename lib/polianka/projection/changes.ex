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
  def apply_with_changes(st, ev) do
    st = %{st | aux: Map.put(st.aux, :__changes, [])}
    st = Projection.apply(st, ev)
    {raw, aux} = Map.pop(st.aux, :__changes, [])
    st = %{st | aux: aux}
    {st, raw |> Enum.reverse() |> Enum.uniq() |> Enum.map(fn {t, k} -> {t, k, if(Db.exists?(st, t, k), do: :put, else: :delete)} end)}
  end

  @doc "Every row of a (finalized) state as `{table, key, row}`; `_rowid` is dropped like `Projection.rows/2`."
  @spec snapshot(map) :: [{String.t(), term, map}]
  def snapshot(st) do
    st = Projection.finalize(st)
    for t <- Schema.tables(), {k, r} <- Db.table(st, t), do: {t, k, Map.delete(r, "_rowid")}
  end
end
