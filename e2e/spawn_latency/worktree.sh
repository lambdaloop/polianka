#!/usr/bin/env bash
# Worktree part of spawn latency: spawn-from-spare on NFS (repo clone under var/l2c).
# Prints "[bench] ... p50 X ms, max Y ms". PE_BENCH_N sets the sample count (default 6).
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO"
export PATH="$REPO/.pixi/envs/default/bin:$PATH" MIX_HOME="$REPO/var/mix" HEX_HOME="$REPO/var/hex"
export MIX_BUILD_ROOT="${MIX_BUILD_ROOT:-$REPO/_build_l2c}" MIX_ENV=test
exec mix test test/worktrees/spawn_bench_test.exs --include bench
