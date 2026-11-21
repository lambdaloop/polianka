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

import_config "#{config_env()}.exs"
