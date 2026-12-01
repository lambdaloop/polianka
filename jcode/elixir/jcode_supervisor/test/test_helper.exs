# Never let a test touch the real jcode home (the default outbox lives there).
System.put_env("JCODE_HOME", Path.join(System.tmp_dir!(), "jsv-test-home-#{System.os_time()}"))

ExUnit.start(capture_log: true)
