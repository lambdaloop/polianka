defmodule PoliankaWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :polianka

  @session_options [
    store: :cookie,
    key: "_polianka_elixir",
    signing_salt: "pe-sess",
    same_site: "Lax",
    max_age: 30 * 24 * 3600
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options], compress: true]

  # no node build: phoenix / LiveView JS straight from the deps, our CSS + hooks from priv/static
  # compressed (zstd/gzip, once per file version) before Plug.Static, which would send the raw file
  plug PoliankaWeb.StaticZip
  plug Plug.Static, at: "/assets/phoenix", from: {:phoenix, "priv/static"}, only: ~w(phoenix.js phoenix.min.js)
  plug Plug.Static, at: "/assets/lv", from: {:phoenix_live_view, "priv/static"}, only: ~w(phoenix_live_view.js phoenix_live_view.min.js)
  plug Plug.Static, at: "/static", from: {:polianka, "priv/static"}, gzip: false

  plug Plug.RequestId
  plug PoliankaWeb.RequestLog
  # /ws/ext: TS roots connect here (wire.json frames, same handshake as the hub)
  plug PoliankaWeb.ExtSocket
  # /ws/edge: one link per machine's edge (spec §9), decisions in Polianka.EdgeLink.Core
  plug PoliankaWeb.EdgeSocket
  plug Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: JSON
  # Secure flag per request (https or trusted X-Forwarded-Proto), max_age from config
  plug PoliankaWeb.SessionPlug, @session_options

  plug PoliankaWeb.Router
end
