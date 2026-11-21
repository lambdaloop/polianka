import Config
config :logger, level: :warning

config :polianka, spike_metrics: true

# Tests that start the core role never touch var/data (a live release may use it).
config :polianka, data_dir: Path.join(System.tmp_dir!(), "pe-test-data-#{System.os_time(:millisecond)}")
