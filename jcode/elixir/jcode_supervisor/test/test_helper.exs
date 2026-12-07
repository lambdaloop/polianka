# Never let a test touch the real jcode home (the default outbox lives there) or the real runtime dir (a failed
# reload writes the reload marker there, which live jcode clients read).
System.put_env("JCODE_HOME", Path.join(System.tmp_dir!(), "jsv-test-home-#{System.os_time()}"))
System.put_env("JCODE_RUNTIME_DIR", Path.join(System.tmp_dir!(), "jsv-test-run-#{System.os_time()}"))

# `:interop` needs the db jcode Rust's interop_fixture test writes (see records_test.exs): run with --only interop.
ExUnit.start(capture_log: true, exclude: [:interop])
