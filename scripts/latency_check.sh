#!/usr/bin/env bash
# Browser -> session send latency with the optimistic echo (see latency_check.py). Uses this repo's pixi `web` env for playwright.
# usage: scripts/latency_check.sh http://localhost:8475 NID [-n 30] [--width 1280] [--json out.json]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$here/../pixi.toml" -e web python "$here/latency_check.py" "$@"
