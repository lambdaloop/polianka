import Config

# Tests never inherit a live hub's environment (systemd drop-ins, a session running inside
# the hub's sandbox): every POLIANKA_*/RELEASE_* variable is dropped before config reads it,
# so a test run can't reach the live data dir, port or cookie (ledger L-7JGF-0087).
if config_env() == :test do
  for {k, _} <- System.get_env(),
      String.starts_with?(k, ["POLIANKA_", "RELEASE_"]),
      k not in ["POLIANKA_SCHEMAS", "POLIANKA_PARITY_DB"],
      do: System.delete_env(k)
end

# Roles: "core", "edge", or "core,edge" (one machine). Empty = library only (tests, spike scripts).
roles =
  System.get_env("POLIANKA_ROLE", if(config_env() == :prod, do: "core,edge", else: ""))
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)

config :polianka, roles: roles

if config_env() != :test do
  config :polianka, migration_fault: System.get_env("POLIANKA_MIGRATION_FAULT", "")
end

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

  # The hub side of the topic-node link (`/ws/topic`, TopicLink.Hub); `polianka-migrate node-setup` turns it on in a
  # running node, this keeps it on across a restart.
  if System.get_env("POLIANKA_TOPIC_LINK") in ["1", "true"], do: config(:polianka, topic_link_enabled: true)
end

# Edge link (spec §9): an edge connects to core's /ws/edge with the host pairing token.
# POLIANKA_CORE_URL (ws://host:port/ws/edge), POLIANKA_EDGE (alias), POLIANKA_EDGE_TOKEN.
# One machine with both roles: no link at all (step 21). Session events are written to core.db by the
# topic writers, commands and blobs go through Polianka.EdgeLink.Local. POLIANKA_REMOTE_EDGES=1 keeps
# EdgeLink.Core and /ws/edge for edges on other machines.
if "edge" in roles and "core" in roles and is_nil(System.get_env("POLIANKA_CORE_URL")) and config_env() != :test do
  config :polianka, :local_edge, true
  if System.get_env("POLIANKA_REMOTE_EDGES") in ["1", "true"], do: config(:polianka, remote_edges: true)
end

if config_env() != :test,
  do: config(:polianka, export_dir: System.get_env("POLIANKA_EXPORT", Path.expand("var/export")))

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

# Topic node (role "topic"): one VM per topic on the topic's home machine, started by bin/polianka-node.
# Its data dir is the topic's own directory under POLIANKA_TOPICS_DIR (local disk, never NFS); the
# runtime, event store and cli.sock live there (Polianka.TopicNode). POLIANKA_TOPIC_MODE=smoke boots read-only.
if "topic" in roles and config_env() != :test do
  topics_dir = System.get_env("POLIANKA_TOPICS_DIR", "/nvme1/karashchukl/polianka-data/topics")
  topic_id = System.get_env("POLIANKA_TOPIC_ID")

  config :polianka, :topic_node,
    id: topic_id,
    topics_dir: topics_dir,
    mode: if(System.get_env("POLIANKA_TOPIC_MODE") == "smoke", do: :smoke, else: :normal),
    halt: true,
    edge: System.get_env("POLIANKA_EDGE", elem(:inet.gethostname(), 1) |> to_string()),
    node_host: System.get_env("POLIANKA_NODE_HOST"),
    home: System.get_env("POLIANKA_JCODE_HOME"),
    repo: System.get_env("POLIANKA_REPO"),
    worktrees_dir: System.get_env("POLIANKA_WORKTREES", Path.expand("var/worktrees")),
    release_sha: System.get_env("POLIANKA_RELEASE_SHA"),
    release_dir: System.get_env("RELEASE_ROOT"),
    locks: System.get_env("POLIANKA_TOPIC_LOCKS") == "1",
    hub_url: System.get_env("POLIANKA_HUB_URL"),
    hub_token: System.get_env("POLIANKA_HUB_TOKEN")

  config :polianka, data_dir: Path.join(topics_dir, topic_id || "_unset")
  if bin = System.get_env("POLIANKA_JCODE_BIN"), do: config(:polianka, jcode_bin: bin)

  prompts = System.get_env("POLIANKA_PROMPTS_DIR") || Application.app_dir(:polianka, "priv/prompts")
  if File.dir?(prompts), do: config(:polianka, prompts_dir: prompts)
end

# Host node (step 7b): bin/polianka-host starts an on-demand edge node for pjcode with
# POLIANKA_HOST_NODE=1 (POLIANKA_ROLE=edge, POLIANKA_CORE_URL mode). It turns the host link on and
# stops itself when idle (Polianka.Host.IdleExit). Unset (the live node) changes nothing.
if System.get_env("POLIANKA_HOST_NODE") in ["1", "true"] do
  # the jcode-supervisor next to the deployed jcode (versions/<H>/jcode-supervisor), else nil = no link
  deployed_supervisor = fn ->
    jcode = System.get_env("JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")

    # follow the symlink chain (builds/current/jcode -> versions/<H>/jcode), at most 10 hops
    real =
      Enum.reduce_while(1..10, jcode, fn _, p ->
        case :file.read_link_all(String.to_charlist(p)) do
          {:ok, target} -> {:cont, Path.expand(to_string(target), Path.dirname(p))}
          _ -> {:halt, p}
        end
      end)

    dir = Path.join(Path.dirname(real), "jcode-supervisor")

    Enum.find([Path.join(dir, "bin/jcode-supervisor"), dir], fn p ->
      match?({:ok, %File.Stat{type: :regular, mode: m}} when Bitwise.band(m, 0o111) != 0, File.stat(p))
    end)
  end

  config :polianka,
    host_node: true,
    host_link: true,
    jcode_supervisor: System.get_env("POLIANKA_JCODE_SUPERVISOR") || deployed_supervisor.()

  if ms = System.get_env("POLIANKA_HOST_IDLE_MS"), do: config(:polianka, host_idle_ms: String.to_integer(ms))
end
