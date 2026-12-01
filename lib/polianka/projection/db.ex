defmodule Polianka.Projection.Db do
  @moduledoc """
  Tiny in-memory table store behind `Polianka.Projection` (pure data, no processes).

  A state holds `tables: %{table => %{key => row}}` where `key` is the primary key value
  (a single value for one-column keys, a tuple otherwise) and `row` a map with every
  column of `Polianka.Projection.Schema` (JSON columns hold decoded terms). `aux` keeps
  the secondary indexes and event-derived facts the Python reducers read from SQL
  (`events` lookups, open status intervals, ...).

  `tables` is that plain map ("map mode": tests, state upgrades) or a
  `Polianka.Projection.Store` (a per-topic projection whose rows live in the topic's ETS table, writes held in a
  functional overlay until the event is committed). Every function below works on both.
  """
  alias Polianka.Projection.{Schema, Store}

  def key(t, row) do
    case Schema.pk(t) do
      [c] -> Map.get(row, c)
      [] -> Map.fetch!(row, "_rowid")
      cs -> cs |> Enum.map(&Map.get(row, &1)) |> List.to_tuple()
    end
  end

  def store?(%{tables: %Store{}}), do: true
  def store?(_), do: false

  def table(%{tables: %Store{} = s}, t), do: Map.new(Store.entries(s, t))
  def table(st, t), do: Map.get(st.tables, t, %{})

  @doc "`[{key, row}]` of a table in key order."
  def entries(%{tables: %Store{} = s}, t), do: Store.entries(s, t)
  def entries(st, t), do: st |> table(t) |> Enum.sort_by(&elem(&1, 0))

  def get(%{tables: %Store{} = s}, t, k), do: Store.get(s, t, k)
  def get(st, t, k), do: st.tables |> Map.get(t, %{}) |> Map.get(k)
  def exists?(st, t, k), do: get(st, t, k) != nil

  def all(%{tables: %Store{} = s}, t), do: s |> Store.entries(t) |> Enum.map(&elem(&1, 1))
  def all(st, t), do: Map.values(table(st, t))

  def where(%{tables: %Store{}} = st, t, pred), do: st |> all(t) |> Enum.filter(pred)
  def where(st, t, pred), do: st |> table(t) |> Map.values() |> Enum.filter(pred)

  @doc "`where/3` for rows whose columns equal `eq` (`%{column => value}`) and pass `pred`: on a Store only matching rows leave ETS."
  def where_eq(st, t, eq, pred \\ fn _ -> true end)

  def where_eq(%{tables: %Store{} = s}, t, eq, pred),
    do: s |> Store.entries_eq(t, eq) |> Enum.map(&elem(&1, 1)) |> Enum.filter(pred)

  def where_eq(st, t, eq, pred), do: where(st, t, fn r -> Enum.all?(eq, fn {c, v} -> r[c] == v end) and pred.(r) end)

  @doc "`where_eq/3` returning only the columns `cols` of each row: on a Store the rest of a wide row stays in ETS."
  def where_eq_cols(%{tables: %Store{} = s}, t, eq, cols),
    do: s |> Store.entries_eq_cols(t, eq, cols) |> Enum.map(&elem(&1, 1))

  def where_eq_cols(st, t, eq, cols), do: st |> where_eq(t, eq) |> Enum.map(&Map.take(&1, cols))

  def first(st, t, pred), do: st |> all(t) |> Enum.find(pred)

  @doc "`first/3` over rows whose columns equal `eq` (see `where_eq/4`)."
  def first_eq(st, t, eq, pred \\ fn _ -> true end), do: st |> where_eq(t, eq, pred) |> List.first()

  @doc "INSERT OR REPLACE: a full new row (defaults for missing columns)."
  def replace(st, t, vals) do
    row = Schema.new_row(t, vals)
    put_row(st, t, key(t, row), row)
  end

  @doc "INSERT OR IGNORE: returns {state, inserted?}."
  def insert_ignore(st, t, vals) do
    row = Schema.new_row(t, vals)
    k = key(t, row)
    if exists?(st, t, k), do: {st, false}, else: {put_row(st, t, k, row), true}
  end

  def insert_ignore!(st, t, vals), do: elem(insert_ignore(st, t, vals), 0)

  @doc "INSERT ... ON CONFLICT DO UPDATE: `fun.(old_row)` on conflict, else a new row from `vals`."
  def upsert(st, t, vals, fun) do
    row = Schema.new_row(t, vals)
    k = key(t, row)

    case get(st, t, k) do
      nil -> put_row(st, t, k, row)
      old -> put_row(st, t, k, fun.(old))
    end
  end

  @doc "UPDATE one row by key: `change` is a map of columns or a fun row -> row. No-op if absent."
  def update(st, _t, nil, _change), do: st

  def update(st, t, k, change) do
    case get(st, t, k) do
      nil -> st
      old -> put_changed(st, t, k, old, apply_change(old, change))
    end
  end

  def update_where(st, t, pred, change) do
    Enum.reduce(entries(st, t), st, fn {k, row}, acc ->
      if pred.(row), do: put_changed(acc, t, k, row, apply_change(row, change)), else: acc
    end)
  end

  def delete(%{tables: %Store{} = s} = st, t, k), do: %{st | tables: Store.del(s, t, k)} |> note(t, k)
  def delete(st, t, k), do: %{st | tables: Map.update(st.tables, t, %{}, &Map.delete(&1, k))} |> note(t, k)

  def delete_where(%{tables: %Store{}} = st, t, pred) do
    st
    |> entries(t)
    |> Enum.filter(fn {_, r} -> pred.(r) end)
    |> Enum.reduce(st, fn {k, _}, acc -> delete(acc, t, k) end)
  end

  def delete_where(st, t, pred) do
    {drop, keep} = st |> table(t) |> Enum.split_with(fn {_, r} -> pred.(r) end)
    Enum.reduce(drop, %{st | tables: Map.put(st.tables, t, Map.new(keep))}, fn {k, _}, acc -> note(acc, t, k) end)
  end

  @doc "An auto-increment id for tables without a primary key (sqlite rowid)."
  def next_rowid(st, t) do
    n = Map.get(st.aux, {:rowid, t}, 0) + 1
    {%{st | aux: Map.put(st.aux, {:rowid, t}, n)}, n}
  end

  def aux(st, k, default \\ nil), do: Map.get(st.aux, k, default)
  def put_aux(st, k, v), do: %{st | aux: Map.put(st.aux, k, v)}
  def update_aux(st, k, default, fun), do: %{st | aux: Map.update(st.aux, k, fun.(default), fun)}

  defp apply_change(row, change) when is_map(change), do: Map.merge(row, change)
  defp apply_change(row, fun) when is_function(fun, 1), do: fun.(row)

  # an UPDATE that leaves the row as it was writes nothing (no change note, no table write, no announcement)
  defp put_changed(st, t, k, old, new), do: if(old === new, do: st, else: put_row(st, t, k, new))

  defp put_row(%{tables: %Store{} = s} = st, t, k, row), do: %{st | tables: Store.put(s, t, k, row)} |> note(t, k)

  defp put_row(st, t, k, row),
    do: %{st | tables: Map.update(st.tables, t, %{k => row}, &Map.put(&1, k, row))} |> note(t, k)

  # Change tracking: only while `Polianka.Projection.Changes` has put `:__changes` in aux (never during a plain
  # `apply/2`, so replays and checkpoints never carry it).
  defp note(%{aux: %{__changes: l} = aux} = st, t, k), do: %{st | aux: %{aux | __changes: [{t, k} | l]}}
  defp note(st, _t, _k), do: st
end
