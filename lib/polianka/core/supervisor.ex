defmodule Polianka.Core.Supervisor do
  @moduledoc "Core role: PubSub, topics and the hub endpoint (§3.2). EventStore joins in phase 1."
  use Supervisor

  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init(_) do
    children = [
      {Phoenix.PubSub, name: Polianka.PubSub},
      {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one, max_restarts: 1000, max_seconds: 1},
      PoliankaWeb.Endpoint
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
