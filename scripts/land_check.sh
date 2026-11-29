#!/bin/sh
# Land check for polianka-elixir worktrees: lint gates, then the full partitioned suite (includes test/upgrade).
# Usage: scripts/land_check.sh [partitions]   (run from the worktree, MIX_ENV=test)
# POSIX sh: the land runner invokes this with sh (dash), which has no pipefail.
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

echo "== lint"
mix lint

echo "== tests (partitioned, includes test/upgrade)"
scripts/test_partitioned.sh "${1:-8}" --exclude known_failure
