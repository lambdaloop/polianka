defmodule PoliankaWeb.Read.Fields do
  @moduledoc """
  Field projection and row slices for the page reads. A table read with `fields: [...]` keeps only those keys of
  each row, so the node sends fewer bytes over its link (a session row carries megabytes of prompts on a big
  topic). `where: [{field, value}]` keeps the rows whose field equals the value (a list of values: any of them),
  so a session page reads its own rows, not the whole table. `limit: n` keeps the first n of those rows (an existence
  probe reads one). Without any of them the rows are returned as they are,
  so a caller that does not ask gets the full rows.
  """

  @doc "The rows matching `where:` (string compare, as the chat feed does) with only the `fields` keys."
  @spec take([map()], keyword()) :: [map()]
  def take(rows, opts) when is_list(rows) do
    rows = rows |> slice(Keyword.get(opts, :where)) |> first(Keyword.get(opts, :limit))

    case Keyword.get(opts, :fields) do
      fields when is_list(fields) -> Enum.map(rows, &Map.take(&1, fields))
      _ -> rows
    end
  end

  @doc """
  The same slice as ETS match-spec guards on the row (`$1`), for the node that holds the table: the rows that do
  not match are never copied out of the table. Binary values only (ids), so it is exactly the compare of `take/2`;
  anything else is left to `take/2`.
  """
  @spec guards(keyword()) :: list()
  def guards(opts) do
    for {field, value} <- Keyword.get(opts, :where) || [], is_binary(field), guard = guard(field, value), do: guard
  end

  defp guard(field, value) when is_binary(value), do: {:"=:=", {:map_get, field, :"$1"}, value}

  defp guard(field, [_ | _] = values) do
    if Enum.all?(values, &is_binary/1),
      do: values |> Enum.map(&guard(field, &1)) |> Enum.reduce(&{:orelse, &1, &2}),
      else: nil
  end

  defp guard(_, _), do: nil

  defp slice(rows, wh) when is_list(wh) do
    Enum.filter(rows, fn row -> Enum.all?(wh, fn {f, v} -> eq?(row, f, v) end) end)
  end

  defp slice(rows, _), do: rows

  defp first(rows, n) when is_integer(n) and n > 0, do: Enum.take(rows, n)
  defp first(rows, _), do: rows

  defp eq?(row, field, values) when is_list(values), do: Enum.any?(values, &eq?(row, field, &1))
  defp eq?(row, field, value), do: is_map(row) and str(Map.get(row, field)) == str(value)

  defp str(v) when is_binary(v) or is_number(v) or is_atom(v), do: to_string(v || "")
  defp str(_), do: nil
end
