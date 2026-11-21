defmodule Polianka.Edge.Supervisor do
  @moduledoc """
  Edge (§3.2): Sessions always (library mode too); with role edge, the per-machine services
  (link, worktrees, build slots, watches) join in phase 2. Sessions has a generous budget
  because each session parks itself as errored after 5 crashes in 60 s (Polianka.Budget,
  moving into a per-session supervisor in phase 2), so a loop never reaches this level.
  """
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 100, max_seconds: 10}
    ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end
end
