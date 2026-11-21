defmodule PoliankaWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :polianka

  plug Plug.RequestId
  plug Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: JSON
  plug Plug.Session,
    store: :cookie,
    key: "_polianka_elixir",
    signing_salt: "pe-sess",
    same_site: "Lax",
    max_age: 30 * 24 * 3600

  plug PoliankaWeb.Router
end
