defmodule Polianka.Core.Bus do
  @moduledoc """
  PubSub and the processes that follow the event store through it (tool handler, export
  view, rollback stream, search), with their own restart budget.

  A PubSub crash kills its linked subscribers. Under the core supervisor that cost one
  restart per subscriber and could use up the core's whole budget, which restarts the
  event store and every topic. Here a PubSub crash restarts the bus subtree in order
  (rest_for_one), and a crash-looping follower spends this budget first. Each follower
  catches up from the store after a restart, so nothing is lost.
  """
  use Supervisor

  def start_link(children), do: Supervisor.start_link(__MODULE__, children, name: __MODULE__)

  @impl true
  def init(followers) do
    children = [{Phoenix.PubSub, name: Polianka.PubSub} | Enum.reject(followers, &is_nil/1)]
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 60)
  end
end
