# Testing

> Running the suite, partitioning, flakes, async rules, and the gates to run before landing. Budget: 2200 tokens.

## Run

| What | Command |
| --- | --- |
| Full suite, default (8 BEAMs with files balanced by measured time, 1840 tests in about 265 s wall at 78c4a34; it moves with machine load) | `MIX_ENV=test mix test` |
| One BEAM, serial in one process | `POLIANKA_TEST_BEAMS=1 MIX_ENV=test mix test` |
| One file (a file or directory argument runs one BEAM) | `MIX_ENV=test mix test test/pi/switch_test.exs` |
| Full run (also `:slow` and `:bench`) | `MIX_ENV=test mix test --include slow --include bench` |
| Fixed seed (to reproduce a failure) | `MIX_ENV=test mix test --seed 115140` |
| Stress one or more files | `MIX_ENV=test mix test --repeat-until-failure 10 test/pi/switch_test.exs` |
| Timing, serial (distorts parallel timing, use for slow-test hunts) | `MIX_ENV=test mix test --slowest 30` |
| End-to-end (own pid namespace) | `e2e/run_isolated.sh` |

`mix test` with no file argument calls `scripts/test_partitioned.sh N` (N = `POLIANKA_TEST_BEAMS`, default 8). The script packs the test files into N bins with longest-processing-time order over `scripts/test_timings.tsv` (seconds per file, unknown files 3 s) and runs each bin as its own `mix test --no-compile <files>` BEAM (the tree is compiled once before). A file heavier than one bin is split into chunks of its tests, each its own BEAM, with `--exclude line:L` for the other chunks' tests (`TEST_SPLIT=0` turns this off), so the tests of one heavy file run at the same time and must not share fixed paths or names. Each BEAM gets its own data and run dirs (`config/test.exs` includes the OS pid) and `nproc / N` scheduler threads (min 2, set with `ERL_FLAGS +S`). Without the cap each BEAM starts one scheduler per core, and 8 BEAMs on a 128-core box oversubscribe it and cause timing flakes. `--slowest` and `--repeat-until-failure` always run one BEAM. The partitions share the machine, so wall time moves with load. Open item: `test/sandbox/landlock_test.exs` "tcp connect rules" once failed in a partitioned run with a `--ro /tmp/adopt-<n>` error. That message names an adopt temp path this test does not use, and the cause was not found; it did not recur in the later serial and partitioned runs checked.

The default run is parallel (ExUnit `max_cases` 256). `--slowest` forces `max_cases: 1`, so use it only to find slow tests.

Before calling a change flake-free, run the affected files with `--repeat-until-failure 10` and the full suite with two or three different `--seed` values.

## Tags and gates

Set in `test/test_helper.exs`. The default run excludes:

- `:slow`: slow round-trip, import and storm tests (`codegen_roundtrip_test.exs`, `import_test.exs`, `storm/storm_test.exs`). Full run includes them.
- `:bench`: timing measurements. Full run includes them.
- `:e2e`: none in `test/`; the end-to-end suite lives in `e2e/`.
- `:pending_fix`: parity rows for routes not built yet (`test/verify/hub_pages_rows_test.exs`).
- `:bwrap`: excluded automatically when nested bwrap cannot run (for example inside a sandbox).
- `:node`: excluded automatically when `node` is not on `PATH`. The TS-table generator tests (`test/tools/gen_defs_test.exs`) need it. On a machine where node is installed only in a version manager, add its `bin` directory to `PATH` before running.

Each automatic exclusion prints a `NOTE:` line at the start of the run.

## Writing tests

- Do not sleep to wait for a process, a message or a file. Use `Polianka.TestWait.until(fun, timeout_ms)` (`test/support/test_wait.ex`) or `assert_receive` on a message the code sends.
- A fixed `Process.sleep` is allowed only to assert that something does not happen (a negative settle). Keep it short and say why in a comment.
- A port that was just opened is not exec'd yet. Before reading its `/proc/<pid>/environ` or `cmdline`, wait until the exec has happened (see `test/jcode/sweep_test.exs`, `await_env/2`).
- Tests that hit a timeout set the time knob small in the test (for example `resume_ack_ms`, `resume_wait_ms`, `launch_backoff_ms`, `ack_clear_ms`, `watch_restore_retry_ms`) and restore it in `on_exit`.
- Use `async: true` only when the test touches no `Application` env, `persistent_term`, registered name, fixed port or shared ETS table. Git-backed, lock-backed and shared-state tests stay `async: false`.
- Give each test its own temp directory (`System.unique_integer`), and never point the data dir at live data. `test_helper.exs` refuses to run unless the data dir is in the temp dir and the endpoint server is off.
- An exec'd command whose output is captured should not stream stdout through a MuonTrap pipe that can exit early. See `lib/polianka/actions/runner.ex` (`@wrapper`, `default_exec`).

## Known flake causes already fixed

- Fixed sleeps racing a timer (ack clear timers in `test/web/ack_test.exs`).
- Port exec race in `test/jcode/sweep_test.exs`.
- Map key order in `test/topic_access_test.exs` (use `Enum.sort` on lists that come from a map).
- Action runner `:epipe` when a fast command exits right after printing (`lib/polianka/actions/runner.ex`).
- Streamed text left in the global `LiveText` ETS table by an earlier test, which replays into the next page and drops a chunk (`test/web/session_live_test.exs`, `end_live_text/1` in setup).
- A deploy refused with "git was slow" because the landed check had a fixed 2 s budget under load (`deps.landed_ms` in `lib/polianka/actions/server.ex`; the deploy tests set 15 s, the slow-check test sets 300 ms).
- A pending-send test that waited on the 100 ms confirm timer and then read the page (`test/web/session_live_test.exs`, test 87): the check is now sent by hand with a 60 s confirm delay, so load cannot change the state first.
- A jobs tracker stored `nil` for its feed before the session feed existed and never re-checked it, so a pending resync timer could win the race in `test/jobs/jobs_test.exs` (`resolve/1` in `lib/polianka/jobs/jobs.ex` now keeps the key absent until the feed is up).
- A test module that other test files depended on was defined inside `test/web/pages_test.exs` (`PagesTestEndpoint`); it now lives in `test/support/` so partitioned runs, which split files over BEAMs, find it.
- `on_exit` cleanup used `File.rm_rf!`, which raises "file already exists" when a background process is still writing; cleanups now use `File.rm_rf`.
- `Daemon.note_lost/2` scans `/proc` and records nothing when the scan races a dying process under load; `test/jcode/sandbox_keep_test.exs` asks again until the note file exists.
- Tests that send `:root_watch` to the edge runtime (`test/edge/runtime_test.exs`, stale-sandbox and `stale_opts` tests) must first wait for the child's status to be `"live"`: only live sessions are respec candidates, so a tick during launch does nothing (`wait_status/4`).
- `Daemon.child_procs/1` reads `/proc/<pid>/environ`, which is empty between fork and exec of a test `sleep` child; `test/jcode/sandbox_keep_test.exs` waits until the expected process shows up.
- A checkout on a network mount (NFS) made every fsync under `tmp/` cost ~13 ms (16x local disk) and stall for seconds under load: the event store reported "wedged", broker `GenServer.call`s timed out at 5 s and surfaced as "broker not running on this edge". `test/test_helper.exs` now makes `tmp` a symlink to a per-checkout directory under the system temp dir, so `@tag :tmp_dir` tests write to local disk. Code that compares paths must expect the resolved one (the broker resolves symlinks; see `work/1` in `test/broker/broker_test.exs`).
- `capture_log` sees every process's log, including a leftover runtime from an earlier test; assert on this test's own topic or id, not on a bare phrase (`test/edge/watch_restore_retry_test.exs`).

## Gates (what to run before landing)

| Gate | Command | Catches |
| --- | --- | --- |
| Lint | `mix lint` | format, credo diff, file size, boundaries, comments, conflict markers, config docs (`docs/lint.md`) |
| Safety | `MIX_ENV=test mix safety` | state shapes, advertised tools, route smoke, replay parity, delivery contracts, release runtime deps, upgrade and latency tests |
| Land check | `scripts/land_check.sh` | `mix lint` plus the partitioned suite |
| Full CI | `scripts/ci.sh` | compile with warnings as errors, xref, sobelow, lint, safety, harness contracts (with `JCODE_BIN`), fault injection (`test/fault`), suite |
| Hot load | `scripts/hot_upgrade_check.sh PREV_REF` | state shapes that a hot load from `PREV_REF` would break |
| Sandbox gate | `scripts/gate.sh [test files]` | lint plus the named test files (or the files this branch affects, else the full suite), run inside the session sandbox |

### Sandbox gate: `scripts/gate.sh`

Run it in your own worktree from a session sandbox. It needs no host command and raises no approval card. It copies `deps` and the seeded `var/mix` and `var/hex` into a writable local directory under `$TMPDIR` (`/tmp/polianka-gate-<hash>`), links `deps`, `_build` and `tmp` there, puts the pixi `mix` first on `PATH`, and sets `MIX_ENV=test`. Logs go to `tmp/gate-lint.log`, `tmp/gate-test.log`. Do not link the read-only checkout's `deps`: `mix` writes into it.

Flow for one change: edit, `git commit` (one line), run `scripts/gate.sh`. A clean tree that passes writes `tmp/gate-stamp.json` with the commit sha. Then `git merge --ff-only <own branch>` in the main checkout runs with no card (`Polianka.Broker.AutoRun`, bound `own_merge`), but only when the stamp names the branch tip. A dirty tree still runs the gate and prints PASS, without a stamp.

**When main moved after your gate** (another session landed first), the stamped commit is no longer a fast-forward and git refuses the merge. You do not poll main for this. `Polianka.Broker.Land` handles it in order:

1. If the rebase onto main is clean, the broker rebases your branch, re-runs `scripts/gate.sh` on the new tip, and fast-forwards main only on a PASS of that exact sha (never a force). Your one message says so ("main moved after your gate ... re-ran the gate (PASS) and landed <sha>"). Nothing to do. The switch is `land_auto_restamp`.
2. If the rebase conflicts or the gate is red, the branch is left as it was and you get ONE message: the reason, the stamped sha, the new main sha, and "rebase onto main and re-run scripts/gate.sh". Fix it and ask for the merge again.
3. If the branch is still not on main `land_nudge_ms` (10 min) after that message, or the same branch failed 3 times, the manager gets a wake ("land failed and needs the manager") with the names and shas, and nudges you or approves a retry.

Every step (stamped, not a fast-forward, re-stamped, landed, stopped) reaches the manager as a muted line. `scripts/lands.py` lists every worktree's land state with ages: no stamp, stamped, STALE (main moved), landed. A watch that passes its `max_runtime` wakes its owner once with "timed out, condition not met" (and the manager). `timeout` on `hub_watch` is only the per-check kill time (at most 600 s): a longer value is taken as the deadline.

The first run compiles deps and `_build` (several minutes); later runs reuse the local copy. `--lint-only` runs lint alone.

Pick by change: docs only, none; one module, its test file plus `mix lint`; process state, delivery or
supervision, `mix safety` too; anything that ships, `scripts/land_check.sh`. `docs/adding-features.md`
lists which test kind covers which change.
