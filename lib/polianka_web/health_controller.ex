defmodule PoliankaWeb.HealthController do
  use Phoenix.Controller, formats: [:json]

  # the report holds values from many processes: the boundary parser keeps the JSON encoder from crashing on a pid or tuple
  def show(conn, _params) do
    {:ok, h} = Polianka.Boundary.Health.parse_health(Polianka.Health.report())
    json(conn, h)
  end
end
