defmodule Polianka.Edge.Commands do
  @moduledoc """
  Dispatch of an edge command (`apply_cmd`) to its family module (step 10). A family module owns the
  ops it lists in `ops/0` and answers `apply(cmd, state)` (op in `cmd["op"]`) with `{reply, state}`. A family names every outside
  effect through `Polianka.Edge.Effects` (never a session, the broker, the harness, a task or the disk directly).
  """
  alias Polianka.Edge.Commands.{Access, Asks, Autonomy, Docs, Lifecycle, Message, Model, Review}

  alias Polianka.Edge.Runtime.Util
  alias Polianka.Topic.Owner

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
      nil -> {Util.err("unknown op #{inspect(op)}"), st}
      # S2: a moved or frozen topic takes no write here; a stop or a close still runs
      mod -> if allowed?(op, st), do: apply_op(mod, op, c, st), else: refused(st)
    end
  end

  # records lane B: settings ops are compared (shadow) or recorded (new) after the family ran; old mode: just runs
  defp apply_op(mod, op, c, st),
    do: Polianka.Records.Settings.around(op, c, st, fn -> mod.apply(Map.put(c, "op", op), st) end)

  @stops ~w(kill complete_session pause close_topic topic_watches)

  defp allowed?(op, st), do: op in @stops or Owner.local?(Map.get(st, :topic))
  defp refused(st), do: {Util.err(Owner.not_local_text()), st}
end
