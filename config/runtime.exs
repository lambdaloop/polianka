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

# Backups and segment exports belong on another filesystem than core.db (spec §6.3).
# POLIANKA_BACKUP_DIR picks it; without it they go beside the data dir, not inside it.
if backup_dir = System.get_env("POLIANKA_BACKUP_DIR") do
  config :polianka, backup_dir: backup_dir
else
  if config_env() != :test, do: config(:polianka, backup_dir: Path.expand("var/backups"))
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

# Edge link (spec §9): an edge connects to core's /ws/edge with the host pairing token.
# POLIANKA_CORE_URL (ws://host:port/ws/edge), POLIANKA_EDGE (alias), POLIANKA_EDGE_TOKEN.
if "edge" in roles and System.get_env("POLIANKA_CORE_URL") do
  data_dir = System.get_env("POLIANKA_DATA", Path.expand("var/data"))

  config :polianka, :edge_link,
    db: Path.join(data_dir, "edge.db"),
    url: System.fetch_env!("POLIANKA_CORE_URL"),
    edge: System.get_env("POLIANKA_EDGE", elem(:inet.gethostname(), 1) |> to_string()),
    token: System.fetch_env!("POLIANKA_EDGE_TOKEN")
end
