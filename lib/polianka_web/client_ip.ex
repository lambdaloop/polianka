defmodule PoliankaWeb.ClientIp do
  @moduledoc """
  The caller's address (TS hub auth/web.py client_ip): X-Forwarded-For is honoured only when the TCP peer
  is a trusted proxy (loopback: `tailscale serve`), and then only its last entry (the one the proxy
  appended; earlier entries are client-controlled). Anything else uses the socket address.
  """
  import Plug.Conn

  def trusted_proxy?(%Plug.Conn{remote_ip: ip}), do: loopback?(ip)

  def get(conn) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    with true <- trusted_proxy?(conn),
         [x | _] <- get_req_header(conn, "x-forwarded-for"),
         last when last != "" <- x |> String.split(",") |> List.last() |> String.trim() |> String.slice(0, 64) do
      last
    else
      _ -> ip
    end
  end

  @doc "X-Forwarded-Host / -Proto from a trusted proxy, else nil."
  def forwarded(conn, h) do
    if trusted_proxy?(conn),
      do: conn |> get_req_header(h) |> List.first() |> then(&(&1 && &1 |> String.split(",") |> hd() |> String.trim()))
  end

  def https?(conn), do: conn.scheme == :https or forwarded(conn, "x-forwarded-proto") == "https"

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?({0, 0, 0, 0, 0, 65535, a, _}), do: div(a, 256) == 127
  defp loopback?(_), do: false
end
