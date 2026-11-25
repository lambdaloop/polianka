#!/usr/bin/env bash
# Land check for polianka-elixir worktrees: lint gates, then the full partitioned suite (includes test/upgrade).
# Usage: scripts/land_check.sh [partitions]   (run from the worktree, MIX_ENV=test)
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test

# credo diff and lint.size compare with the merge base: fail loudly when there is none (shallow clone)
git merge-base main HEAD >/dev/null || { echo "land check: no merge base with main (shallow clone?)"; exit 1; }

echo "== lint"
mix lint

echo "== tests (partitioned, includes test/upgrade)"
scripts/test_partitioned.sh "${1:-8}" --exclude known_failure
