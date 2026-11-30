#!/bin/sh
# Land check for polianka-elixir worktrees: lint gates, then the tests the diff can affect.
# Usage: scripts/land_check.sh [partitions]   (run from the worktree, MIX_ENV=test)
# Lint always runs in full. Tests: scripts/affected_tests.py picks the test files that depend on the
# changed modules (diff main...HEAD). A change it cannot trace (config, mix.exs, scripts, deleted or
# module-less files, a large diff) runs the full suite. POLIANKA_FULL_SUITE=1 forces the full suite.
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

# Runs one stage with its wall time; a failing stage stops the check with its exit code.
stage() {
  name=$1; shift
  s=$(date +%s)
  echo "== $name"
  if "$@"; then rc=0; else rc=$?; fi
  echo "== $name: $(( $(date +%s) - s )) s, exit $rc"
  [ "$rc" = 0 ] || exit "$rc"
}

stage lint mix lint

mkdir -p tmp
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

if [ "$mode" = full ]; then
  stage tests scripts/test_partitioned.sh "${1:-8}" --exclude known_failure
elif [ -s tmp/affected-tests.txt ]; then
  stage tests env TEST_FILE_LIST=tmp/affected-tests.txt scripts/test_partitioned.sh "${1:-8}" --exclude known_failure
else
  echo "== tests: none affected by this diff"
fi
