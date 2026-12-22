import Config
config :logger, level: :warning

config :polianka, spike_metrics: true

# the suite was written with the human named Lili: tests of the unset name put "" (test/polianka/human_test.exs)
config :polianka, user_display_name: "Lili"
# the suite was written against LSF (Polianka.Scheduler); none-profile tests put job_scheduler: "none"
config :polianka, job_scheduler: "lsf", job_host_example: "login1.int.janelia.org"

# The OS pid keeps the parallel BEAMs of `mix test` (scripts/test_partitioned.sh, several started in the same ms) apart.
# Tests that start the core role never touch var/data (a live release may use it).
config :polianka, data_dir: Path.join(System.tmp_dir!(), "pe-test-data-#{System.pid()}-#{System.os_time(:millisecond)}")

# edge_state.db without an fsync per commit (synchronous=NORMAL): tests never survive an OS crash, and ~11 ms per
# sync put made the grant trace replay (thousands of puts) time out
config :polianka, persist_fsync: false

# no boot copy of topic node blobs into the hub store (it would read the host's real topic folders)
config :polianka, blob_backfill: false

# reconnect backoff in tests: 1 ms base instead of 250 ms
config :polianka, :test_session_backoff_base_ms, 1

# no spare pool per test repo (default 4 spares = a background build per fresh repo, ~17 s of worktree_test);
# the tests that exercise spares pass `spares:` to Worktrees.ensure_repo themselves
config :polianka, :worktree_spares, 0

# local.json socket (pi adapters) in a private tmp dir
config :polianka,
       :runtime_dir,
       Path.join(System.tmp_dir!(), "pe-test-run-#{System.pid()}-#{System.os_time(:millisecond)}")

config :polianka,
  warm_topics: false,
  search: false,
  capture: false

# sub-calls never reach the real jcode login in tests (test/subcall/jcode_test.exs uses a fake jcode)
config :polianka, :subcall, jcode: false, thinking_lines: false

# sessions are unsandboxed in tests unless a test opts in (sandbox: true / a map)
config :polianka, sandbox: false, egress: false, sandbox_selftest: false

# blob GC may trash/delete only in tests; live stays dry-run until Lili approves
config :polianka, blob_gc_apply: true

# SessionLive coalesces own-event refreshes per burst; 0 = refresh on every event (tests assert right after a send)
config :polianka, :test_session_ev_ms, 0

# sandbox specs in tests bind only what a test grants: no toolchain homes of the machine running the tests
# (test/sandbox/standard_writable_test.exs sets the defaults itself)
config :polianka, sandbox_extra_rw: []

# no user or project config file layers in tests (tests set values with Polianka.Config.put_test/2 or app env)
config :polianka, config_user_file: nil, config_project_file: nil, config_install_file: nil

# session events use the link path (Sink.Remote) unless a test opts into the direct writer (step 21)
config :polianka, :test_event_sink, :remote

# jcode frames over this are dropped: the live cap is 256 MiB, tests build frames over it and need a small one
config :polianka, jcode_max_line: 16 * 1024 * 1024
