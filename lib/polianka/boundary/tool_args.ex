defmodule Polianka.Boundary.ToolArgs do
  @moduledoc """
  Boundary parser for the `args` of a tool request frame. Tools read `args` as a string-keyed
  map. `nil` is `%{}`, a JSON object in text is decoded, atom keys become strings. Anything else
  (a list, a number, JSON that is not an object) is an `{:error, reason}`.
  """

  @spec parse_tool_args(term()) :: {:ok, %{required(String.t()) => term()}} | {:error, String.t()}
  def parse_tool_args(nil), do: {:ok, %{}}

  # labels are stripped at ingress, so no stored tool arg, claim, note or intent carries one
  def parse_tool_args(%{} = a) when not is_struct(a) do
    m = Map.new(a, fn {k, v} -> {if(is_atom(k), do: Atom.to_string(k), else: k), v} end)
    {:ok, Polianka.ContextRef.strip_deep(m)}
  end

  def parse_tool_args(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, %{} = a} -> parse_tool_args(a)
      _ -> {:error, "tool args must be an object"}
    end
  end

  def parse_tool_args(_), do: {:error, "tool args must be an object"}
end
