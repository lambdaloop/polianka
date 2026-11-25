#!/usr/bin/env bash
# CI gate for polianka-elixir. Run from the repo root with mix on PATH (pixi run ci).
# Each step is a gate from the safety-changes spec. Steps are added as their items land.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test

echo "== compile, warnings as errors"
mix compile --force --warnings-as-errors

echo "== test, warnings as errors"
mix test --warnings-as-errors
