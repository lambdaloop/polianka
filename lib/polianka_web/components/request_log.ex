defmodule PoliankaWeb.RequestLog do
  @moduledoc "One log line per HTTP request (route, status, ms) with Logger metadata (spec §10)."
  require Logger
  @behaviour Plug

  @impl true
  def init(o), do: o

  @impl true
  def call(conn, _) do
    t0 = System.monotonic_time()

    Plug.Conn.register_before_send(conn, fn conn ->
      ms = System.convert_time_unit(System.monotonic_time() - t0, :native, :microsecond) / 1000

      Logger.info("#{conn.method} #{conn.request_path} #{conn.status} #{Float.round(ms, 1)}ms",
        route: conn.request_path,
        status: conn.status,
        ms: ms
      )

      conn
    end)
  end
end
