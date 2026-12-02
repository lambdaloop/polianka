#!/bin/sh
# Land check for polianka-elixir worktrees: lint and the tests the diff can affect.
# Usage: scripts/land_check.sh [partitions]   (run from the worktree, MIX_ENV=test; default 16 BEAMs on a node with
# 64 or more cores, else 8)
# Compiles once, then runs lint and the tests at the same time, so the check takes the longer of the two, not
# their sum. Lint always runs in full. Tests: scripts/affected_tests.py picks the test files that depend on the
# changed modules (diff main...HEAD). A change it cannot trace (config, mix.exs, scripts, deleted or module-less
# files, a large diff) runs the full suite. POLIANKA_FULL_SUITE=1 forces the full suite. POLIANKA_FAST_GATE=1 (the gate
# of a merge into main) never runs the full suite on the selector's say-so: its tests stage is skipped and says why.
# A failing lint stops the tests at once. Output order: the lint output and its "== lint: N s" line come after
# the tests, because lint runs in the background and its log is printed when it has finished.
# A diff that touches jcode/ also runs cargo check on the jcode workspace and both protocol test suites, beside lint
# and the tests in their own session; that output comes last.
# Each stage prints its wall time. POSIX sh: the land runner invokes this with sh (dash), which has no pipefail.
set -eu
# This script's own path: the jcode stage runs it again in its own session (--jcode).
self="$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")"
# Check the tree this is started from: a land runs the main checkout's copy of this script with the tree as cwd.
# Started from a directory without mix.exs, it checks the repo that holds this script.
[ -f mix.exs ] || cd "$(dirname "$0")/.."
export MIX_ENV=test

# The land runner may not have the pixi env on PATH: use the env's own mix, erl and elixir when mix is missing.
if ! command -v mix >/dev/null 2>&1 && [ -x .pixi/envs/default/bin/mix ]; then
  export PATH="$PWD/.pixi/envs/default/bin:$PATH"
fi

# Stops a stage that runs in its own session (the tests, the jcode stage); $1 holds its pid, which setsid made the
# session id. A group signal is not enough: GNU timeout moves each mix test into its own process group, so it would
# survive. A session signal reaches every process of the stage. KILL follows TERM for anything still there after 5 s.
stop_session() {
  [ -s "$1" ] || return 0
  sid=$(cat "$1")
  if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -s "$sid" 2>/dev/null || return 0
    i=0
    while [ "$i" -lt 10 ] && pgrep -s "$sid" >/dev/null 2>&1; do sleep 0.5; i=$((i + 1)); done
    pkill -KILL -s "$sid" 2>/dev/null || true
  else
    kill -s TERM -- "-$sid" 2>/dev/null || true
  fi
}
stop_tests() { stop_session tmp/tests.pid; }

# Cargo's target dir for the jcode stage, shared between lands on node-local disk: <node-local>/polianka-build when
# writable (LAND_CHECK_LOCAL, default /nvme1/<user>), else the topic's node-local build dir that the tree's _build links
# into (a session's land runs in its sandbox, where only that one is writable). Empty when neither: jcode/target in
# the tree, on NFS and cold every land.
landcheck_target() {
  l=${LAND_CHECK_LOCAL:-/nvme1/$(id -un)}
  if [ -d "$l" ] && [ -w "$l" ]; then echo "$l/polianka-build/jcode-landcheck-target"; return 0; fi
  [ -L _build ] || return 0
  b=$(readlink -f _build) || return 0
  t=$(dirname "$(dirname "$b")")
  if [ -d "$t" ] && [ -w "$t" ]; then echo "$t/jcode-landcheck-target"; fi
  return 0
}

# cargo in jcode/, in the shared target dir when there is one. Cargo judges the workspace's own crates fresh by file
# mtime, which says nothing about another tree's files, so each run holds the dir's lock (flock) and first cleans every
# workspace member out of it: those crates always build from this tree, and only the registry crates (keyed by
# version) come from earlier lands. When that cleaning fails, cargo builds in jcode/target instead.
jcargo() {
  if [ -n "$jtarget" ]; then flock "$jtarget.lock" sh "$self" --cargo "$jtarget" "$@"; else (cd jcode && cargo "$@"); fi
}

# The locked part of jcargo (--cargo): $1 is the shared target dir, the rest are cargo's arguments.
cargo_shared() {
  t=$1
  shift
  cd jcode
  members=$(cargo metadata --offline --no-deps --format-version 1 2>/dev/null |
    sed -n 's/.*"workspace_members":\[\([^]]*\)\].*/\1/p' | tr ',' '\n' | sed -n 's/^"\(.*\)"$/-p \1/p')
  # shellcheck disable=SC2086 # one -p and one package id per word
  if [ -n "$members" ] && CARGO_TARGET_DIR=$t cargo clean --offline --quiet $members; then
    export CARGO_TARGET_DIR="$t"
  else
    echo "jcode: could not clean the workspace crates out of $t, so cargo builds in jcode/target"
  fi
  exec cargo "$@"
}
if [ "${1:-}" = --cargo ]; then
  shift
  cargo_shared "$@"
fi

# jcode/ is the Rust workspace: when the diff touches it, cargo checks the jcode package and its tests.
jcode_stage() {
  echo "== jcode"
  s=$(date +%s)
  command -v cargo >/dev/null 2>&1 || PATH="$HOME/.cargo/bin:$PATH"
  jtarget=
  if [ -z "${CARGO_TARGET_DIR:-}" ] && command -v flock >/dev/null 2>&1; then
    jtarget=$(landcheck_target)
    [ -z "$jtarget" ] || mkdir -p "$jtarget" || jtarget=
  fi
  [ -z "$jtarget" ] || echo "jcode: cargo target $jtarget"
  if jcargo check --offline --quiet -p jcode --all-targets >tmp/jcode-check.log 2>&1; then jrc=0; else jrc=$?; fi
  echo "== jcode: $(( $(date +%s) - s )) s, exit $jrc"
  if [ "$jrc" != 0 ]; then tail -60 tmp/jcode-check.log; return "$jrc"; fi

  # The supervisor protocol (jcode/protocol) has a Rust and an Elixir side; both test against the same schema and
  # fixtures, so a change on one side that the other lacks fails here. The jcode supervisor app (jcode_supervisor,
  # built on the Elixir side) runs its tests in the same stage.
  echo "== jcode protocol"
  s=$(date +%s)
  if jcargo test --offline --quiet -p jcode-supervisor-protocol >tmp/jcode-protocol.log 2>&1 &&
     (cd jcode/elixir/jcode_protocol && MIX_ENV=test mix test) >>tmp/jcode-protocol.log 2>&1 &&
     (cd jcode/elixir/jcode_supervisor && MIX_ENV=test mix test) >>tmp/jcode-protocol.log 2>&1; then prc=0; else prc=$?; fi
  echo "== jcode protocol: $(( $(date +%s) - s )) s, exit $prc"
  if [ "$prc" != 0 ]; then tail -60 tmp/jcode-protocol.log; return "$prc"; fi
}

# The jcode stage, started by the check below in its own session: output to tmp/jcode.log, exit code to tmp/jcode.rc.
# A failure stops the tests at once, as a lint failure does.
if [ "${1:-}" = --jcode ]; then
  if jcode_stage >tmp/jcode.log 2>&1; then jrc=0; else jrc=$?; fi
  echo "$jrc" >tmp/jcode.rc
  [ "$jrc" = 0 ] || stop_tests
  exit "$jrc"
fi

# credo diff and lint.size compare with the merge base: fail loudly when there is none (shallow clone)
git merge-base main HEAD >/dev/null || { echo "land check: no merge base with main (shallow clone?)"; exit 1; }

mkdir -p tmp
rm -f tmp/lint.rc tmp/lint.end tmp/lint.log tmp/tests.pid tmp/jcode.rc tmp/jcode.log tmp/jcode.pid tmp/select.rc tmp/select.secs

# Whatever way the check ends (a failure, a signal from the land runner), the stages in their own sessions end with it.
trap 'stop_session tmp/jcode.pid; stop_session tmp/tests.pid' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# The jcode stage needs neither the Elixir build nor lint: it starts first and runs beside all of them, in its own
# session so a failure elsewhere can stop all of it.
jcode_pid=
if git diff --name-only main...HEAD -- jcode | grep -q .; then
  echo "jcode/ changed: cargo check and the protocol tests run beside lint and the tests (output after them)"
  setsid sh "$self" --jcode </dev/null &
  jcode_pid=$!
  echo "$jcode_pid" >tmp/jcode.pid
fi

# The test selector reads only git and the sources, so it runs while mix compiles; its result is read below.
select_pid=
if [ "${POLIANKA_FULL_SUITE:-0}" != 1 ] && command -v python3 >/dev/null 2>&1; then
  (
    s=$(date +%s)
    if python3 scripts/affected_tests.py main >tmp/affected-tests.txt 2>tmp/affected-reason.txt; then src=0; else src=$?; fi
    echo $(( $(date +%s) - s )) >tmp/select.secs
    echo "$src" >tmp/select.rc
  ) &
  select_pid=$!
fi

# Compile once, so lint and the test BEAMs never compile the same _build at the same time.
echo "== compile"
s=$(date +%s)
if mix compile >tmp/compile.log 2>&1; then crc=0; else crc=$?; fi
echo "== compile: $(( $(date +%s) - s )) s, exit $crc"
if [ "$crc" != 0 ]; then cat tmp/compile.log; exit "$crc"; fi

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
elif [ -z "$select_pid" ]; then
  why="full suite: no python3 for the selector"
else
  wait "$select_pid" 2>/dev/null || true
  if [ "$(cat tmp/select.rc 2>/dev/null || echo 1)" = 0 ]; then mode=subset; fi
  why=$(cat tmp/affected-reason.txt 2>/dev/null || true)
  [ -n "$why" ] || why="full suite: the selector failed"
fi
# the fast gate skips the full suite unless POLIANKA_FULL_SUITE=1 asks for it
if [ "${POLIANKA_FAST_GATE:-0}" = 1 ] && [ "$mode" = full ] && [ "${POLIANKA_FULL_SUITE:-0}" != 1 ]; then mode=skip; fi
echo "$why"
# the selector's own time (it ran during compile), then how long the check waited for it
echo "== select tests: $(cat tmp/select.secs 2>/dev/null || echo 0) s, waited $(( $(date +%s) - s )) s, mode $mode"

# Test BEAMs: the tests mostly wait on git and timers, not on CPU, so on a big node 16 BEAMs run the full suite in
# about 110 s where 8 take about 140 s, for the same CPU time (128 cores, load 30). Smaller nodes keep 8.
beams=${1:-}
if [ -z "$beams" ]; then
  if [ "$(nproc 2>/dev/null || echo 8)" -ge 64 ]; then beams=16; else beams=8; fi
fi

# The test stage runs in its own process group (setsid), so a lint failure can stop all of it.
trc=0
tests_start=$(date +%s)
if [ "$mode" = skip ]; then
  echo "== tests: skipped by the fast gate (a merge runs no full suite)"
elif [ "$mode" = full ] || [ -s tmp/affected-tests.txt ]; then
  echo "== tests"
  if [ "$mode" = full ]; then
    setsid env TEST_SKIP_COMPILE=1 scripts/test_partitioned.sh "$beams" --exclude known_failure &
  else
    setsid env TEST_SKIP_COMPILE=1 TEST_FILE_LIST=tmp/affected-tests.txt scripts/test_partitioned.sh "$beams" --exclude known_failure &
  fi
  tpid=$!
  echo "$tpid" >tmp/tests.pid
  # Lint or the jcode stage may have failed before the session was known: then nothing else needs to run.
  if [ -s tmp/lint.rc ] && [ "$(cat tmp/lint.rc)" != 0 ]; then stop_tests; fi
  if [ -s tmp/jcode.rc ] && [ "$(cat tmp/jcode.rc)" != 0 ]; then stop_tests; fi
  if wait "$tpid"; then trc=0; else trc=$?; fi
  rm -f tmp/tests.pid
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

# Collect the jcode stage. When lint or the tests failed its result no longer matters: stop it instead.
jrc=0
if [ -n "$jcode_pid" ]; then
  if [ "$lrc" != 0 ] || { [ "$trc" != 0 ] && ! [ -s tmp/jcode.rc ]; }; then
    stop_session tmp/jcode.pid
    wait "$jcode_pid" 2>/dev/null || true
    echo "== jcode: stopped, lint or the tests failed"
  else
    wait "$jcode_pid" 2>/dev/null || true
    jrc=$(cat tmp/jcode.rc 2>/dev/null || echo 1)
    cat tmp/jcode.log 2>/dev/null || true
  fi
  rm -f tmp/jcode.pid
fi

# A stage that failed comes before the tests it stopped.
[ "$lrc" = 0 ] || exit "$lrc"
[ "$jrc" = 0 ] || exit "$jrc"
[ "$trc" = 0 ] || exit "$trc"
