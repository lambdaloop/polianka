defmodule Polianka.Application do
  @moduledoc """
  Supervision tree (spec §3.2). Roles come from POLIANKA_ROLE:

      Polianka.Supervisor (one_for_one)
      ├ Registry, Sessions DynamicSupervisor   (always: library mode for tests and spike scripts)
      ├ Core.Supervisor   (role core)  PubSub, Topics DynamicSupervisor, Endpoint
      └ Edge.Supervisor   (role edge)  edge-local services (link, worktrees, build slots, watches)

  A session never takes its parent down: Sessions allows many restarts, and the
  per-session budget (Polianka.Budget) parks a crash-looping session as errored.
  """
  use Application

  @impl true
  def start(_type, _args) do
    Polianka.Metrics.init()
    Polianka.Budget.init()
    roles = Application.get_env(:polianka, :roles, [])

    children =
      [
        {Registry, keys: :unique, name: Polianka.Registry},
        {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 1000, max_seconds: 1}
      ] ++
        if("core" in roles, do: [Polianka.Core.Supervisor], else: []) ++
        if("edge" in roles, do: [Polianka.Edge.Supervisor], else: [])

    Supervisor.start_link(children, strategy: :one_for_one, name: Polianka.Supervisor)
  end
end
