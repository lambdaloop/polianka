import Config

# Tests never inherit a live hub's environment (systemd drop-ins, a session running inside
# the hub's sandbox): every POLIANKA_*/RELEASE_* variable is dropped before config reads it,
# so a test run can't reach the live data dir, port or cookie (ledger L-7JGF-0087).
if config_env() == :test do
  for {k, _} <- System.get_env(), String.starts_with?(k, ["POLIANKA_", "RELEASE_"]),
      k not in ["POLIANKA_SCHEMAS", "POLIANKA_PARITY_DB"],
      do: System.delete_env(k)
end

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

# Online core.db snapshots at these UTC hours (default every 6 h), and new blob files
# mirrored to <backup dir>/blobs, so a core.db on local disk always has an off-machine copy.
if config_env() != :test do
  hours =
    System.get_env("POLIANKA_BACKUP_HOURS", "3,9,15,21")
    |> String.split(",", trim: true)
    |> Enum.map(&String.to_integer(String.trim(&1)))

  config :polianka, backup_hours: hours

  if System.get_env("POLIANKA_BLOB_MIRROR") != "0" do
    bdir = System.get_env("POLIANKA_BACKUP_DIR") || Path.expand("var/backups")
    config :polianka, blob_mirror_dir: Path.join(bdir, "blobs")
  end
end

if "core" in roles do
  port = String.to_integer(System.get_env("POLIANKA_PORT", "8452"))

  # Screenshot nodes on a data copy only; refused on the public port.
  if System.get_env("POLIANKA_AUTOLOGIN") == "1" and port not in [8442, 8452] do
    config :polianka, autologin: "lili"
  end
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

  # Listen address and TLS (row 9): POLIANKA_BIND (default 0.0.0.0) and
  # POLIANKA_TLS_CERT + POLIANKA_TLS_KEY for direct https.
  {:ok, ip} = :inet.parse_address(String.to_charlist(System.get_env("POLIANKA_BIND", "0.0.0.0")))
  cert = System.get_env("POLIANKA_TLS_CERT")
  key = System.get_env("POLIANKA_TLS_KEY")

  listen =
    if cert && key,
      do: [https: [ip: ip, port: port, certfile: cert, keyfile: key], http: false],
      else: [http: [ip: ip, port: port]]

  config :polianka, PoliankaWeb.Endpoint, [server: true, secret_key_base: secret] ++ listen
end

# Edge link (spec §9): an edge connects to core's /ws/edge with the host pairing token.
# POLIANKA_CORE_URL (ws://host:port/ws/edge), POLIANKA_EDGE (alias), POLIANKA_EDGE_TOKEN.
# One machine with both roles: the edge links to its own core over loopback, with a
# token kept in the data dir (0600) and registered as an ext host token for this edge.
if "edge" in roles and "core" in roles and is_nil(System.get_env("POLIANKA_CORE_URL")) and config_env() != :test do
  data_dir = System.get_env("POLIANKA_DATA", Path.expand("var/data"))
  port = System.get_env("POLIANKA_PORT", "8452")
  edge = System.get_env("POLIANKA_EDGE", elem(:inet.gethostname(), 1) |> to_string())
  token_file = Path.join(data_dir, "edge_token")

  token =
    case File.read(token_file) do
      {:ok, t} when byte_size(t) >= 32 ->
        String.trim(t)

      _ ->
        File.mkdir_p!(data_dir)
        t = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        File.write!(token_file, t)
        File.chmod!(token_file, 0o600)
        t
    end

  config :polianka, :ext_hosts, %{token => edge}

  config :polianka, :edge_link,
    db: Path.join(data_dir, "edge.db"),
    url: "ws://127.0.0.1:#{port}/ws/edge",
    edge: edge,
    token: token
end

if config_env() != :test and System.get_env("POLIANKA_ROLLBACK") != "0",
  do: config(:polianka, rollback_db: System.get_env("POLIANKA_ROLLBACK_DB", Path.expand("var/rollback/hub-events.db")))

if config_env() != :test, do: config(:polianka, export_dir: System.get_env("POLIANKA_EXPORT", Path.expand("var/export")))
if config_env() != :test, do: config(:polianka, cache_dir: System.get_env("POLIANKA_CACHE", Path.expand("var/cache")))

if "edge" in roles and System.get_env("POLIANKA_CORE_URL") do
  data_dir = System.get_env("POLIANKA_DATA", Path.expand("var/data"))

  config :polianka, :edge_link,
    db: Path.join(data_dir, "edge.db"),
    url: System.fetch_env!("POLIANKA_CORE_URL"),
    edge: System.get_env("POLIANKA_EDGE", elem(:inet.gethostname(), 1) |> to_string()),
    token: System.fetch_env!("POLIANKA_EDGE_TOKEN")
end

# The edge runtime (native topics): applies core commands to this machine's jcode sessions.
# POLIANKA_REPO gives workers a worktree from its spare pool; POLIANKA_JCODE_BIN pins the binary.
if "edge" in roles and config_env() != :test do
  data_dir = System.get_env("POLIANKA_DATA", Path.expand("var/data"))
  edge_root = Path.join(data_dir, "edge")

  config :polianka, :edge_runtime,
    root: edge_root,
    edge: System.get_env("POLIANKA_EDGE", elem(:inet.gethostname(), 1) |> to_string()),
    home: System.get_env("POLIANKA_JCODE_HOME", Path.join(edge_root, "home")),
    repo: System.get_env("POLIANKA_REPO"),
    worktrees_dir: System.get_env("POLIANKA_WORKTREES", Path.expand("var/worktrees"))

  if bin = System.get_env("POLIANKA_JCODE_BIN"), do: config(:polianka, jcode_bin: bin)

  # role prompts and modes: the prompt library vendored in priv/prompts (ext/prompts layout)
  prompts = System.get_env("POLIANKA_PROMPTS_DIR") || Application.app_dir(:polianka, "priv/prompts")
  if File.dir?(prompts), do: config(:polianka, prompts_dir: prompts)
end
