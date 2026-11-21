defmodule PoliankaWeb.Origin do
  @moduledoc """
  LiveView socket origin check. A page may be served under several names
  (localhost, the LAN name, a tailscale serve proxy on another port), so the
  origin is accepted when its host is one of this machine's own names, in any
  scheme or port, or listed in POLIANKA_ORIGINS (comma separated hosts).
  """

  def check(%URI{host: host}) when is_binary(host), do: allowed?(String.downcase(host))
  def check(_), do: false

  def allowed?(host) do
    short = short_name()

    host in ["localhost", "127.0.0.1", "::1", short] or
      String.starts_with?(host, short <> ".") or host in extra()
  end

  defp short_name do
    {:ok, h} = :inet.gethostname()
    h |> to_string() |> String.downcase() |> String.split(".") |> hd()
  end

  defp extra do
    (System.get_env("POLIANKA_ORIGINS") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
  end
end
