defmodule Polianka.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Polianka.Metrics.init()
    Polianka.Budget.init()
    children = [
      {Registry, keys: :unique, name: Polianka.Registry},
      {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 1000, max_seconds: 1}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Polianka.Supervisor)
  end
end
