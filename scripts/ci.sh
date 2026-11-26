#!/usr/bin/env bash
# CI gate for polianka-elixir. Run from the repo root with mix on PATH (pixi run ci).
# Each step is a gate from the safety-changes spec. Steps are added as their items land.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test

echo "== compile, warnings as errors"
mix compile --force --warnings-as-errors

echo "== state shape gate (@vsn bump when a state struct changes)"
mix polianka.state_shapes

echo "== xref cycles (new ones only) and unused lock entries"
scripts/xref_gate.sh

echo "== sobelow (findings baselined in scripts/sobelow_baseline.txt; any new finding fails)"
mix sobelow --format json --threshold low | elixir scripts/sobelow_gate.exs

echo "== function components without attr (count must not grow)"
elixir scripts/attr_count.exs

echo "== mix lint (credo diff, size, boundary, comments, robust, config docs, polianka.lint)"
mix lint

echo "== safety nets (advertised tools, routes, replay parity, delivery contracts, upgrade)"
mix safety --warnings-as-errors

# Harness v2 (step 19): delivery contracts C1-C9 plus the adapter tests against a real jcode build.
# Skipped unless JCODE_BIN names the binary (the flag :harness_v2 on, POLIANKA_JCODE_BIN pinned).
if [ -n "${JCODE_BIN:-}" ]; then
  echo "== harness v2 contracts C1-C9 against $JCODE_BIN"
  POLIANKA_JCODE_BIN="$JCODE_BIN" mix test test/contract/delivery_test.exs test/jcode/harness_hello_test.exs test/jcode/harness_acks_test.exs test/jcode/real_daemon_test.exs --warnings-as-errors
else
  echo "== harness v2 contracts against JCODE_BIN: skipped (JCODE_BIN unset)"
fi

echo "== fault injection (kill topic server, call timeout, failing disk write)"
mix test test/fault --warnings-as-errors

# Tests tagged @tag :known_failure are pre-existing failures; each tag has a
# reason comment above it. They run in plain `mix test` but do not gate CI.
# The suite runs in CI_PARTITIONS parallel BEAMs (default 8); one BEAM takes 10+ minutes.
echo "== test, warnings as errors (known_failure excluded)"
scripts/test_partitioned.sh "${CI_PARTITIONS:-8}" --warnings-as-errors --exclude known_failure
