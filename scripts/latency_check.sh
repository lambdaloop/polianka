#!/usr/bin/env bash
# Browser -> session send latency with the optimistic echo (see latency_check.py). Uses the polianka checkout's pixi env for playwright.
# usage: scripts/latency_check.sh http://localhost:8475 NID [-n 30] [--width 1280] [--json out.json]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/latency_check.py" "$@"
