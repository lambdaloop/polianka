import Config

# jcode Elixir logs to stderr (stdout is not used).
config :logger, :default_handler, config: [type: :standard_error]
