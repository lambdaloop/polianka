defmodule JcodeSupervisor.Application do
  @moduledoc """
  The OTP application. Its tree is empty: the parent is started by `JcodeSupervisor.main/1` (the release
  command), not at boot, so tests and `iex -S mix` start parents themselves.
  """

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([], strategy: :one_for_one, name: JcodeSupervisor.AppSupervisor)
  end
end
