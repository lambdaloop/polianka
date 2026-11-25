defmodule Polianka.Boundary.Health do
  @moduledoc """
  Boundary parser for the health report before it is rendered (`/health` JSON and the status
  page). Values come from many processes: a pid, a tuple or a struct would crash the JSON encoder.
  `parse_health/1` keeps strings, numbers, booleans, `nil`, maps and lists (checked recursively)
  and turns everything else into its `inspect/1` text. Keys become strings.
  """

  @spec parse_health(term()) :: {:ok, %{required(String.t()) => term()}} | {:error, :not_a_map}
  def parse_health(%{} = h) when not is_struct(h), do: {:ok, Map.new(h, fn {k, v} -> {key(k), value(v)} end)}
  def parse_health(_), do: {:error, :not_a_map}

  defp key(k) when is_binary(k), do: if(String.valid?(k), do: k, else: inspect(k))
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: inspect(k)

  defp value(v) when is_binary(v), do: if(String.valid?(v), do: v, else: inspect(v))
  defp value(v) when is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp value(v) when is_atom(v), do: Atom.to_string(v)
  defp value(%{} = m) when not is_struct(m), do: Map.new(m, fn {k, x} -> {key(k), value(x)} end)
  defp value(l) when is_list(l), do: Enum.map(l, &value/1)
  defp value(other), do: inspect(other)
end
