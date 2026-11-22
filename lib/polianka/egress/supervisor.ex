defmodule Polianka.Egress.Supervisor do
  @moduledoc """
  Egress supervision: a `Polianka.Egress.Registry` (session id -> listener, one
  per node) and a DynamicSupervisor named `name` (default this module) for
  per-session listeners. Add `Polianka.Egress.Supervisor` to the app tree.
  """
  use Supervisor
  @vsn 2

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, name, name: :"#{name}.Top")
  end

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @impl true
  def init(name) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: Polianka.Egress.Registry},
        {DynamicSupervisor, strategy: :one_for_one, name: name}
      ],
      strategy: :one_for_all
    )
  end
end
