defmodule Polianka.Edge.Commands do
  @moduledoc """
  Dispatch of an edge command (`apply_cmd`) to its family module (step 10). A family module owns the
  ops it lists in `ops/0` and answers `apply(cmd, state)` (op in `cmd["op"]`) with `{reply, state}`. A family names every outside
  effect through `Polianka.Edge.Effects` (never a session, the broker, the harness, a task or the disk directly).
  """
  alias Polianka.Edge.Commands.{Access, Asks, Autonomy, Docs, Lifecycle, Message, Model, Review}

  @families [Access, Asks, Autonomy, Docs, Lifecycle, Message, Model, Review]

  @doc "Every op a family module owns."
  @spec all_ops() :: [String.t()]
  def all_ops, do: Enum.flat_map(@families, & &1.ops())

  @doc "Family module that owns `op`, or nil."
  @spec family(String.t()) :: module | nil
  def family(op), do: Enum.find(@families, &(op in &1.ops()))

  @doc "Run `op` in its family."
  @spec run(String.t(), map, map) :: {map, map}
  def run(op, c, st) do
    case family(op) do
      nil -> {Polianka.Edge.Runtime.Util.err("unknown op #{inspect(op)}"), st}
      mod -> mod.apply(Map.put(c, "op", op), st)
    end
  end
end
