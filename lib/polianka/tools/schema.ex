defmodule Polianka.Tools.Schema do
  @moduledoc """
  Validator for the tool argument schemas (the TypeBox subset in defs.json: type,
  properties, required, items, anyOf, const, additionalProperties). Same rules as
  `Polianka.Protocol`, whose checker only takes bundle definition names.
  """

  @spec validate(map, term) :: :ok | {:error, String.t()}
  def validate(schema, v) do
    case check(schema, v, "$") do
      [] -> :ok
      [e | _] -> {:error, e}
    end
  end

  defp check(s, v, p) when is_map(s) do
    Enum.flat_map(s, fn
      {"type", t} ->
        type(t, v, p)

      {"const", c} ->
        if v == c, do: [], else: ["#{p}: expected #{inspect(c)}"]

      {"enum", e} ->
        if v in e, do: [], else: ["#{p}: #{inspect(v)} not in enum"]

      {"properties", props} when is_map(v) ->
        Enum.flat_map(props, fn {k, ps} ->
          case Map.fetch(v, k) do
            {:ok, x} -> check(ps, x, "#{p}.#{k}")
            :error -> []
          end
        end)

      {"required", req} when is_map(v) ->
        for k <- req, not Map.has_key?(v, k), do: "#{p}: missing #{k}"

      {"additionalProperties", ap} when is_map(v) and is_map(ap) ->
        known = Map.get(s, "properties", %{})
        for {k, x} <- v, not Map.has_key?(known, k), e <- check(ap, x, "#{p}.#{k}"), do: e

      {"items", is} when is_list(v) and is_map(is) ->
        v |> Enum.with_index() |> Enum.flat_map(fn {x, i} -> check(is, x, "#{p}[#{i}]") end)

      {"anyOf", alts} ->
        if Enum.any?(alts, &(check(&1, v, p) == [])),
          do: [],
          else: ["#{p}: matches no anyOf branch"]

      _ ->
        []
    end)
  end

  defp check(_, _, _), do: []

  defp type(t, v, p) do
    ok =
      case t do
        "object" -> is_map(v)
        "array" -> is_list(v)
        "string" -> is_binary(v)
        "integer" -> is_integer(v)
        "number" -> is_number(v)
        "boolean" -> is_boolean(v)
        "null" -> is_nil(v)
        _ -> true
      end

    if ok, do: [], else: ["#{p}: expected #{t}"]
  end
end
