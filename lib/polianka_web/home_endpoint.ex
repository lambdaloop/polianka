defmodule PoliankaWeb.HomeEndpoint do
  @moduledoc """
  The web endpoint a machine agent runs for the topics it homes (spec c15, `Polianka.Machine.Pages`). Same
  router, LiveViews and session cookie as `PoliankaWeb.Endpoint`; no edge or topic sockets (those stay on the
  hub). Requests here are told apart by `machine?/1` (the conn's or socket's endpoint).
  """
  use Phoenix.Endpoint, otp_app: :polianka

  @session_options [
    store: :cookie,
    key: "_polianka_elixir",
    signing_salt: "pe-sess",
    same_site: "Lax",
    max_age: 30 * 24 * 3600
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options], compress: true, max_frame_size: 256 * 1_048_576]

  plug PoliankaWeb.StaticZip
  plug Plug.Static, at: "/assets/phoenix", from: {:phoenix, "priv/static"}, only: ~w(phoenix.js phoenix.min.js)

  plug Plug.Static,
    at: "/assets/lv",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.js phoenix_live_view.min.js)

  plug Plug.Static, at: "/static", from: {:polianka, "priv/static"}, gzip: false

  plug Plug.RequestId
  plug PoliankaWeb.RequestLog
  plug Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: JSON
  plug PoliankaWeb.SessionPlug, @session_options

  plug PoliankaWeb.Router

  @doc "True for a conn or LiveView socket served by this endpoint (a machine's home pages)."
  def machine?(%Plug.Conn{private: %{phoenix_endpoint: __MODULE__}}), do: true
  def machine?(%Phoenix.LiveView.Socket{endpoint: __MODULE__}), do: true
  def machine?(_), do: false
end
