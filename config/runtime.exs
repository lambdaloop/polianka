import Config

# Roles: "core", "edge", or "core,edge" (one machine). Empty = library only (tests, spike scripts).
roles =
  System.get_env("POLIANKA_ROLE", if(config_env() == :prod, do: "core,edge", else: ""))
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)

config :polianka, roles: roles

config :polianka, data_dir: System.get_env("POLIANKA_DATA", Path.expand("var/data"))

if "core" in roles do
  port = String.to_integer(System.get_env("POLIANKA_PORT", "8452"))
  secret =
    System.get_env("POLIANKA_SECRET_KEY_BASE") ||
      Base.encode64(:crypto.hash(:sha512, "polianka-elixir-dev-" <> to_string(port)))

  config :polianka, PoliankaWeb.Endpoint,
    server: true,
    http: [ip: {0, 0, 0, 0}, port: port],
    secret_key_base: secret
end
