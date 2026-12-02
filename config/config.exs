import Config

config :polianka, PoliankaWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  # The hub is reached by several names (hostname, tailnet name, 127.0.0.1): a LiveView socket
  # must come from the same origin as the page it was served on.
  check_origin: {PoliankaWeb.Origin, :check, []},
  render_errors: [formats: [json: PoliankaWeb.ErrorJSON], layout: false],
  pubsub_server: Polianka.PubSub,
  live_view: [signing_salt: "polianka-lv"],
  server: false

config :logger, :default_formatter, format: "$time $metadata[$level] $message\n"
config :phoenix, :json_library, JSON

# Host link (step 7): jcode Elixir supervisors connect back to the hub over a local socket.
# Off by default; turning it on needs an edge (node) restart. `jcode_supervisor` is the
# jcode-supervisor binary sessions are launched under (nil: plain jcode, no link).
config :polianka, host_link: false, jcode_supervisor: nil

# Host node (step 7b): an on-demand edge node for pjcode that exits when idle (Polianka.Host.IdleExit).
# Only bin/polianka-host turns it on (POLIANKA_HOST_NODE=1); the hub never runs as one.
config :polianka, host_node: false, host_idle_ms: 60_000

import_config "#{config_env()}.exs"
