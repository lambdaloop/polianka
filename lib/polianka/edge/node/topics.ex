defmodule Polianka.Edge.Node.Topics do
  @moduledoc """
  The node's `DynamicSupervisor` of per-topic `Edge.TopicSup` trees (step 10), one per topic that has sessions or
  traffic. A topic that crashes restarts alone (its own `max_restarts`); the node and the other topics keep running.
  """
  # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
  def name(inst), do: Module.concat(inst, Topics)

  defp opts(inst), do: [strategy: :one_for_one, max_restarts: 20, max_seconds: 60, name: name(inst)]

  def child_spec(inst) do
    %{
      id: __MODULE__,
      start: {DynamicSupervisor, :start_link, [opts(inst)]},
      type: :supervisor
    }
  end
end
