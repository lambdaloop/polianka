defmodule PoliankaWeb.Read.Fields do
  @moduledoc """
  Field projection for the page reads. A table read with `fields: [...]` keeps only those keys of each row, so the
  node sends fewer bytes over its link (a session row carries megabytes of prompts on a big topic). Without
  `fields:` the rows are returned as they are, so a caller that does not ask gets the full rows.
  """

  @doc "The rows with only the `fields` keys (string keys, as table rows have), or unchanged without `fields:`."
  @spec take([map()], keyword()) :: [map()]
  def take(rows, opts) when is_list(rows) do
    case Keyword.get(opts, :fields) do
      fields when is_list(fields) -> Enum.map(rows, &Map.take(&1, fields))
      _ -> rows
    end
  end
end
