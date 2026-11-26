defmodule Polianka.Projection.Db do
  @moduledoc """
  Tiny in-memory table store behind `Polianka.Projection` (pure data, no processes).

  A state holds `tables: %{table => %{key => row}}` where `key` is the primary key value
  (a single value for one-column keys, a tuple otherwise) and `row` a map with every
  column of `Polianka.Projection.Schema` (JSON columns hold decoded terms). `aux` keeps
  the secondary indexes and event-derived facts the Python reducers read from SQL
  (`events` lookups, open status intervals, ...).
  """
  alias Polianka.Projection.Schema

  def key(t, row) do
    case Schema.pk(t) do
      [c] -> Map.get(row, c)
      [] -> Map.fetch!(row, "_rowid")
      cs -> cs |> Enum.map(&Map.get(row, &1)) |> List.to_tuple()
    end
  end

  def table(st, t), do: Map.get(st.tables, t, %{})
  def get(st, t, k), do: st.tables |> Map.get(t, %{}) |> Map.get(k)
  def exists?(st, t, k), do: get(st, t, k) != nil
  def all(st, t), do: Map.values(table(st, t))
  def where(st, t, pred), do: st |> table(t) |> Map.values() |> Enum.filter(pred)
  def first(st, t, pred), do: st |> table(t) |> Map.values() |> Enum.find(pred)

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
      old -> put_row(st, t, k, apply_change(old, change))
    end
  end

  def update_where(st, t, pred, change) do
    Enum.reduce(table(st, t), st, fn {k, row}, acc ->
      if pred.(row), do: put_row(acc, t, k, apply_change(row, change)), else: acc
    end)
  end

  def delete(st, t, k), do: %{st | tables: Map.update(st.tables, t, %{}, &Map.delete(&1, k))} |> note(t, k)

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

  defp put_row(st, t, k, row), do: %{st | tables: Map.update(st.tables, t, %{k => row}, &Map.put(&1, k, row))} |> note(t, k)

  # Change tracking: only while `Polianka.Projection.Changes` has put `:__changes` in aux (never during a plain
  # `apply/2`, so replays and checkpoints never carry it).
  defp note(%{aux: %{__changes: l} = aux} = st, t, k), do: %{st | aux: %{aux | __changes: [{t, k} | l]}}
  defp note(st, _t, _k), do: st
end
