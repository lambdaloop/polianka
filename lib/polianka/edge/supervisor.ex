defmodule Polianka.Edge.Supervisor do
  @moduledoc "Edge role: per-machine services (§3.2). Link, worktrees, build slots and watches join in phase 2."
  use Supervisor

  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init(_) do
    Supervisor.init([], strategy: :one_for_one)
  end
end
