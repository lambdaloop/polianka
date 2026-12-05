defmodule Polianka.Tools.Hub.CardEscalation do
  @moduledoc """
  Queues a "now" item for the manager when a delegated card's wake failed after every retry (stage 1 wake reliability).

  Lives in the tools layer: the topic (core) sends this command down, and only this module reaches the root server,
  so the core to edge lint stays clean.
  """

  alias Polianka.Root.Server, as: RootServer

  @doc "Queues `item` in the manager queue of `topic`'s root session. Returns `:no_root` when no root server runs."
  def enqueue(topic, item) do
    case RootServer.whereis(topic) do
      pid when is_pid(pid) -> RootServer.enqueue(pid, item)
      _ -> :no_root
    end
  end
end
