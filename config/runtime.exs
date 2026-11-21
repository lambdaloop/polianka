import Config

# Roles: "core", "edge", or "core,edge" (one machine). Empty = library only (tests, spike scripts).
roles =
  System.get_env("POLIANKA_ROLE", if(config_env() == :prod, do: "core,edge", else: ""))
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)

config :polianka, roles: roles

if config_env() != :test or System.get_env("POLIANKA_DATA") do
  config :polianka, data_dir: System.get_env("POLIANKA_DATA", Path.expand("var/data"))
end

if "core" in roles do
  port = String.to_integer(System.get_env("POLIANKA_PORT", "8452"))
  # Random secret kept in the data dir (0600), so session cookies cannot be forged.
  data_dir = System.get_env("POLIANKA_DATA", Path.expand("var/data"))
  secret_file = Path.join(data_dir, "secret_key_base")

  secret =
    System.get_env("POLIANKA_SECRET_KEY_BASE") ||
      case File.read(secret_file) do
        {:ok, s} when byte_size(s) >= 64 ->
          String.trim(s)

        _ ->
          File.mkdir_p!(data_dir)
          s = Base.encode64(:crypto.strong_rand_bytes(48))
          File.write!(secret_file, s)
          File.chmod!(secret_file, 0o600)
          s
      end

  config :polianka, PoliankaWeb.Endpoint,
    server: true,
    http: [ip: {0, 0, 0, 0}, port: port],
    secret_key_base: secret
end
