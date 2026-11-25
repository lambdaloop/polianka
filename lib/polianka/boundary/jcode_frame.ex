defmodule Polianka.Boundary.JcodeFrame do
  @moduledoc """
  Boundary parser for a frame from the jcode daemon socket (`"ev"` names the event).
  Unknown keys are kept in `extra`. A missing or non-binary `"ev"` is `{:error, {:missing, "ev"}}`.
  """
  @enforce_keys [:ev]
  defstruct [:ev, extra: %{}]

  @type t :: %__MODULE__{ev: String.t(), extra: %{optional(String.t()) => term()}}

  @spec parse(term()) :: {:ok, t()} | {:error, term()}
  def parse(%{} = m) when not is_struct(m) do
    m = Map.new(m, fn {k, v} -> {if(is_atom(k), do: Atom.to_string(k), else: k), v} end)

    case m["ev"] do
      k when is_binary(k) and k != "" -> {:ok, %__MODULE__{ev: k, extra: Map.delete(m, "ev")}}
      _ -> {:error, {:missing, "ev"}}
    end
  end

  def parse(_), do: {:error, :not_a_map}

  @doc "The frame as the wire map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{ev: k, extra: e}), do: Map.put(e, "ev", k)
end
