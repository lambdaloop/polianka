#!/bin/sh
# Land check for polianka-elixir worktrees: lint and the tests the diff can affect.
# Usage: scripts/land_check.sh [partitions]   (run from the worktree, MIX_ENV=test)
# Compiles once, then runs lint and the tests at the same time, so the check takes the longer of the two, not
# their sum. Lint always runs in full. Tests: scripts/affected_tests.py picks the test files that depend on the
# changed modules (diff main...HEAD). A change it cannot trace (config, mix.exs, scripts, deleted or module-less
# files, a large diff) runs the full suite. POLIANKA_FULL_SUITE=1 forces the full suite.
# A failing lint stops the tests at once. Output order: the lint output and its "== lint: N s" line come after
# the tests, because lint runs in the background and its log is printed when it has finished.
# A diff that touches jcode/ also runs cargo check on the jcode workspace and both protocol test suites (last stage).
# Each stage prints its wall time. POSIX sh: the land runner invokes this with sh (dash), which has no pipefail.
set -eu
# Check the tree this is started from: a land runs the main checkout's copy of this script with the tree as cwd.
# Started from a directory without mix.exs, it checks the repo that holds this script.
[ -f mix.exs ] || cd "$(dirname "$0")/.."
export MIX_ENV=test

# The land runner may not have the pixi env on PATH: use the env's own mix, erl and elixir when mix is missing.
if ! command -v mix >/dev/null 2>&1 && [ -x .pixi/envs/default/bin/mix ]; then
  export PATH="$PWD/.pixi/envs/default/bin:$PATH"
fi

# credo diff and lint.size compare with the merge base: fail loudly when there is none (shallow clone)
git merge-base main HEAD >/dev/null || { echo "land check: no merge base with main (shallow clone?)"; exit 1; }

mkdir -p tmp
rm -f tmp/lint.rc tmp/lint.end tmp/lint.log tmp/tests.pid

# Compile once, so lint and the test BEAMs never compile the same _build at the same time.
echo "== compile"
s=$(date +%s)
if mix compile >tmp/compile.log 2>&1; then crc=0; else crc=$?; fi
echo "== compile: $(( $(date +%s) - s )) s, exit $crc"
if [ "$crc" != 0 ]; then cat tmp/compile.log; exit "$crc"; fi

# Stops the test run when lint fails. setsid made the run its own session, and the session id is the run's pid.
# A group signal is not enough: GNU timeout moves each mix test into its own process group, so it would survive.
# A session signal reaches every process of the run. KILL follows TERM after 5 s for anything that ignored it.
stop_tests() {
  [ -s tmp/tests.pid ] || return 0
  sid=$(cat tmp/tests.pid)
  if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -s "$sid" 2>/dev/null || true
    sleep 5
    pkill -KILL -s "$sid" 2>/dev/null || true
  else
    kill -s TERM -- "-$sid" 2>/dev/null || true
  fi
}

# Lint in the background: its output goes to tmp/lint.log and is printed after the tests; its exit code and end
# time are written when it finishes, so the stage time is lint's own, not the time we waited for it.
# "if" keeps set -e from ending this subshell before the exit code is written.
echo "== lint"
lint_start=$(date +%s)
(
  if mix lint >tmp/lint.log 2>&1; then lrc=0; else lrc=$?; fi
  date +%s >tmp/lint.end
  echo "$lrc" >tmp/lint.rc
  [ "$lrc" = 0 ] || stop_tests
) &
lint_pid=$!

echo "== select tests"
s=$(date +%s)
mode=full
if [ "${POLIANKA_FULL_SUITE:-0}" = 1 ]; then
  why="POLIANKA_FULL_SUITE=1"
elif command -v python3 >/dev/null 2>&1 && python3 scripts/affected_tests.py main >tmp/affected-tests.txt 2>tmp/affected-reason.txt; then
  mode=subset
  why=$(cat tmp/affected-reason.txt)
else
  why=$(cat tmp/affected-reason.txt 2>/dev/null || true)
  [ -n "$why" ] || why="full suite: no python3 for the selector"
fi
echo "$why"
echo "== select tests: $(( $(date +%s) - s )) s, mode $mode"

# The test stage runs in its own process group (setsid), so a lint failure can stop all of it.
trc=0
tests_start=$(date +%s)
if [ "$mode" = full ] || [ -s tmp/affected-tests.txt ]; then
  echo "== tests"
  if [ "$mode" = full ]; then
    setsid env TEST_SKIP_COMPILE=1 scripts/test_partitioned.sh "${1:-8}" --exclude known_failure &
  else
    setsid env TEST_SKIP_COMPILE=1 TEST_FILE_LIST=tmp/affected-tests.txt scripts/test_partitioned.sh "${1:-8}" --exclude known_failure &
  fi
  tpid=$!
  echo "$tpid" >tmp/tests.pid
  # Lint may have failed before the group was known: then nothing else needs to run.
  if [ -s tmp/lint.rc ] && [ "$(cat tmp/lint.rc)" != 0 ]; then stop_tests; fi
  if wait "$tpid"; then trc=0; else trc=$?; fi
  echo "== tests: $(( $(date +%s) - tests_start )) s, exit $trc"
else
  echo "== tests: none affected by this diff"
fi

# Collect lint: wait for it, print its output, and report its own time.
wait "$lint_pid" 2>/dev/null || true
lrc=$(cat tmp/lint.rc 2>/dev/null || echo 1)
lend=$(cat tmp/lint.end 2>/dev/null || date +%s)
cat tmp/lint.log
echo "== lint: $(( lend - lint_start )) s, exit $lrc"

[ "$lrc" = 0 ] || exit "$lrc"
[ "$trc" = 0 ] || exit "$trc"

# jcode/ is the Rust workspace: when the diff touches it, cargo checks the jcode package and its tests. The target dir is
# shared between lands on node-local disk when there is one (cargo locks it, so lands queue), else jcode/target.
if git diff --name-only main...HEAD -- jcode | grep -q .; then
  echo "== jcode"
  s=$(date +%s)
  command -v cargo >/dev/null 2>&1 || PATH="$HOME/.cargo/bin:$PATH"
  if [ -z "${CARGO_TARGET_DIR:-}" ] && [ -d "/nvme1/$(id -un)" ] && [ -w "/nvme1/$(id -un)" ]; then
    export CARGO_TARGET_DIR="/nvme1/$(id -un)/polianka-build/jcode-landcheck-target"
  fi
  if (cd jcode && cargo check --offline --quiet -p jcode --all-targets) >tmp/jcode-check.log 2>&1; then jrc=0; else jrc=$?; fi
  echo "== jcode: $(( $(date +%s) - s )) s, exit $jrc"
  if [ "$jrc" != 0 ]; then tail -60 tmp/jcode-check.log; exit "$jrc"; fi

  # The supervisor protocol (jcode/protocol) has a Rust and an Elixir side; both test against the same schema and
  # fixtures, so a change on one side that the other lacks fails here. The jcode supervisor app (jcode_supervisor,
  # built on the Elixir side) runs its tests in the same stage.
  echo "== jcode protocol"
  s=$(date +%s)
  if (cd jcode && cargo test --offline --quiet -p jcode-supervisor-protocol) >tmp/jcode-protocol.log 2>&1 &&
     (cd jcode/elixir/jcode_protocol && MIX_ENV=test mix test) >>tmp/jcode-protocol.log 2>&1 &&
     (cd jcode/elixir/jcode_supervisor && MIX_ENV=test mix test) >>tmp/jcode-protocol.log 2>&1; then prc=0; else prc=$?; fi
  echo "== jcode protocol: $(( $(date +%s) - s )) s, exit $prc"
  if [ "$prc" != 0 ]; then tail -60 tmp/jcode-protocol.log; exit "$prc"; fi
fi
