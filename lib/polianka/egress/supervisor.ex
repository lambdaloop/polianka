defmodule Polianka.Egress.Supervisor do
  @moduledoc "DynamicSupervisor for per-session egress listeners. Add `Polianka.Egress.Supervisor` to the app tree."
  use DynamicSupervisor
  @vsn 1

  def start_link(opts \\ []),
    do: DynamicSupervisor.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(:ok), do: DynamicSupervisor.init(strategy: :one_for_one)
end
