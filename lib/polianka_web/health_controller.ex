defmodule PoliankaWeb.HealthController do
  use Phoenix.Controller, formats: [:json]

  def show(conn, _params) do
    json(conn, Polianka.Health.report())
  end
end
