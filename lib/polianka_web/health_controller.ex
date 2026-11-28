defmodule PoliankaWeb.HealthController do
  use Phoenix.Controller, formats: [:json]

  # the report holds values from many processes: the boundary parser keeps the JSON encoder from crashing on a pid or tuple
  def show(conn, _params) do
    {code, body} = body(Polianka.Health.report())
    conn |> put_status(code) |> json(body)
  end

  @doc false
  # {http status, JSON body}: a report the parser refuses is a degraded answer, never a 500 on a public route
  def body(report) do
    case Polianka.Boundary.Health.parse_health(report) do
      {:ok, h} -> {200, h}
      {:error, reason} -> {503, %{"status" => "degraded", "error" => "unreadable health report: #{reason}"}}
    end
  end
end
