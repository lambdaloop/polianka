defmodule Polianka.Boundary.EdgeFrame do
  @moduledoc """
  Boundary parser for a frame on `/ws/edge` (`"t"` names the frame type).
  Unknown keys are kept in `extra`. A missing or non-binary `"t"` is `{:error, {:missing, "t"}}`.
  """
  @enforce_keys [:t]
  defstruct [:t, extra: %{}]

  @type t :: %__MODULE__{t: String.t(), extra: %{optional(String.t()) => term()}}

  @spec parse(term()) :: {:ok, t()} | {:error, term()}
  def parse(%{} = m) when not is_struct(m) do
    m = Map.new(m, fn {k, v} -> {if(is_atom(k), do: Atom.to_string(k), else: k), v} end)

    case m["t"] do
      k when is_binary(k) and k != "" -> {:ok, %__MODULE__{t: k, extra: Map.delete(m, "t")}}
      _ -> {:error, {:missing, "t"}}
    end
  end

  def parse(_), do: {:error, :not_a_map}

  @doc "The frame as the wire map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{t: k, extra: e}), do: Map.put(e, "t", k)
end
