defmodule PoliankaWeb.SameOrigin do
  @moduledoc """
  CSRF defence for the session-authed JSON API (TS hub auth/web.py:9-11): a state-changing request
  (anything but GET/HEAD/OPTIONS) must carry an Origin (or, failing that, a Referer) whose host:port is
  this hub's, and a browser-marked `Sec-Fetch-Site: cross-site` is refused. The hub's own host is the
  Host header, or X-Forwarded-Host when the peer is a trusted loopback proxy.
  """
  import Plug.Conn
  @behaviour Plug
  @safe ~w(GET HEAD OPTIONS)

  @impl true
  def init(o), do: o

  @impl true
  def call(%Plug.Conn{method: m} = conn, _) when m in @safe, do: conn

  def call(conn, _) do
    if ok?(conn),
      do: conn,
      else:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(403, ~s({"error":"cross-origin request refused"}))
        |> halt()
  end

  def ok?(conn) do
    site = conn |> get_req_header("sec-fetch-site") |> List.first()
    src = conn |> get_req_header("origin") |> List.first() || conn |> get_req_header("referer") |> List.first()

    site != "cross-site" and is_binary(src) and src != "null" and authority(URI.parse(src)) in own(conn)
  end

  defp own(conn) do
    fwd = PoliankaWeb.ClientIp.forwarded(conn, "x-forwarded-host")
    proto = if PoliankaWeb.ClientIp.https?(conn), do: "https", else: to_string(conn.scheme)
    host = conn |> get_req_header("host") |> List.first() || "#{conn.host}:#{conn.port}"
    for h <- Enum.reject([fwd, host], &is_nil/1), do: norm(h, proto)
  end

  defp authority(%URI{host: h, port: p, scheme: s}) when is_binary(h), do: norm("#{h}:#{p}", s)
  defp authority(_), do: :none

  # "host[:port]" → "host:port" with the scheme's default port filled in
  defp norm(hp, scheme) do
    case URI.parse("#{scheme}://#{hp}") do
      %URI{host: h, port: p} when is_binary(h) -> String.downcase(h) <> ":" <> to_string(p)
      _ -> :bad
    end
  end
end
