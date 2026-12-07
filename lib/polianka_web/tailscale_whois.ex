defmodule PoliankaWeb.TailscaleWhois do
  @moduledoc """
  The tailnet login of the person behind a request (lane L, spec c15 home auth). A home is reached through
  `tailscale serve`, which proxies from loopback and sets `Tailscale-User-Login` on every tailnet request; the
  header is believed only from a trusted (loopback) proxy, like `PoliankaWeb.ClientIp`. A request that did not
  come through the proxy has no login.

  The Tailscale LocalAPI `whois?addr=` lookup (for a home bound straight to its tailnet address) is not wired:
  the project has no HTTP client that speaks over the LocalAPI unix socket. `config :polianka,
  :tailscale_whois` may name a `{module, function}` taking the conn and returning a login or nil.
  """
  alias PoliankaWeb.ClientIp

  @header "tailscale-user-login"

  @spec login(Plug.Conn.t()) :: String.t() | nil
  def login(conn) do
    case Application.get_env(:polianka, :tailscale_whois) do
      {m, f} -> apply(m, f, [conn])
      _ -> header_login(conn)
    end
  end

  @spec header_login(Plug.Conn.t()) :: String.t() | nil
  def header_login(conn) do
    with true <- ClientIp.trusted_proxy?(conn),
         [login | _] when login != "" <- Plug.Conn.get_req_header(conn, @header) do
      String.slice(login, 0, 256)
    else
      _ -> nil
    end
  end
end
