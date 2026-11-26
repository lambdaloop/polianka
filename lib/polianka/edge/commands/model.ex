defmodule Polianka.Edge.Commands.Model do
  @moduledoc "Pure part of the `set_model`/`set_thinking_level` family (step 10)."

  @doc "The rpc body of a model or thinking-level command."
  @spec request(String.t(), map) :: map
  def request(op, c), do: Map.merge(c["args"] || %{}, Map.take(c, ~w(provider modelId model level))) |> Map.put("type", op)
end
