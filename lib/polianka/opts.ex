defmodule Polianka.Opts do
  @moduledoc """
  Keyword option validation at internal API entry points (safety item 21).

  `validate!/2` checks `opts` against a NimbleOptions schema and raises
  `NimbleOptions.ValidationError` naming the bad key, instead of letting a typo or a wrong
  type reach `Keyword.get` defaults and fail later (or never).
  """

  @doc "Validate `opts` against `schema` (a keyword list in NimbleOptions format); returns the validated opts."
  @spec validate!(keyword(), keyword()) :: keyword()
  def validate!(opts, schema) when is_list(opts), do: NimbleOptions.validate!(opts, schema)

  def validate!(other, _schema),
    do: raise(ArgumentError, "expected a keyword list of options, got: #{inspect(other)}")
end
