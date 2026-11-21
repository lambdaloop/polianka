defmodule PoliankaWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :polianka

  plug Plug.RequestId
  plug Plug.Parsers, parsers: [:json], pass: ["*/*"], json_decoder: JSON
  plug PoliankaWeb.Router
end
