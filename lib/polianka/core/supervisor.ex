defmodule Polianka.Core.Supervisor do
  @moduledoc """
  Core role (§3.2): PubSub, topics and the hub endpoint; EventStore joins in phase 1.
  one_for_one: a PubSub or Endpoint crash never restarts the Topic.Servers. The endpoint
  sits in its own supervisor so a crash-looping web layer (port in use, plug bug) uses up
  its own budget and then the core's, never the edge's sessions.
  """
  use Supervisor

  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init(_) do
    children = [
      {Phoenix.PubSub, name: Polianka.PubSub},
      {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one, max_restarts: 100, max_seconds: 10},
      %{
        id: PoliankaWeb.Supervisor,
        type: :supervisor,
        start: {Supervisor, :start_link, [[PoliankaWeb.Endpoint], [strategy: :one_for_one, name: PoliankaWeb.Supervisor, max_restarts: 3, max_seconds: 5]]}
      }
    ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end
end
