#!/usr/bin/env bash
# CI gate for polianka-elixir. Run from the repo root with mix on PATH (pixi run ci).
# Each step is a gate from the safety-changes spec. Steps are added as their items land.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test

echo "== compile, warnings as errors"
mix compile --force --warnings-as-errors

# Tests tagged @tag :known_failure are pre-existing failures; each tag has a
# reason comment above it. They run in plain `mix test` but do not gate CI.
echo "== test, warnings as errors (known_failure excluded)"
mix test --warnings-as-errors --exclude known_failure
