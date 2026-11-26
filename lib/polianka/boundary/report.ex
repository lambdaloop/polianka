defmodule Polianka.Boundary.Report do
  @moduledoc """
  Boundary parser for a stored report doc (`reports` entity `"report"`, the map
  `Polianka.Tools.Hub.Report` builds). Only `"session"` is required; `blocks` and `folded`
  default to `[]`, `rev` to 0. Unknown keys (answer, pin, variant, ...) stay in `extra`.
  """
  alias Polianka.Boundary.Parse

  @enforce_keys [:session, :extra]
  defstruct [:session, :title, :subtitle, :result, :updated_at, rev: 0, blocks: [], folded: [], extra: %{}]

  @type t :: %__MODULE__{}

  @keys ~w(session rev title subtitle result blocks folded updated_at)

  @spec parse(term()) :: {:ok, t()} | {:error, term()}
  def parse(raw) do
    Parse.check(:report, raw, fn
      %{} = m when not is_struct(m) ->
        m = Parse.stringify(m)

        with {:ok, session} <- session(m["session"]),
             {:ok, blocks} <- list(m, "blocks"),
             {:ok, folded} <- list(m, "folded") do
          {f, extra} = Parse.split(__MODULE__, m, @keys)
          rev = if is_integer(f.rev), do: f.rev, else: 0

          {:ok,
           struct!(
             __MODULE__,
             %{f | session: session, rev: rev, blocks: blocks, folded: folded} |> Map.put(:extra, extra)
           )}
        end

      _ ->
        {:error, :not_a_map}
    end)
  end

  @doc "The doc as the string-keyed map the report code reads."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{extra: e} = r) do
    Map.merge(e, %{
      "session" => r.session,
      "rev" => r.rev,
      "title" => r.title,
      "subtitle" => r.subtitle,
      "result" => r.result,
      "blocks" => r.blocks,
      "folded" => r.folded,
      "updated_at" => r.updated_at
    })
  end

  defp session(s) when is_binary(s) and s != "", do: {:ok, s}
  defp session(_), do: {:error, {:missing, "session"}}

  defp list(m, k) do
    case m[k] do
      nil -> {:ok, []}
      l when is_list(l) -> {:ok, l}
      _ -> {:error, {:missing, k}}
    end
  end
end
