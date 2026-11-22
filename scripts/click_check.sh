#!/usr/bin/env bash
# Dead-click check for hub pages (see click_check.py). Uses the polianka checkout's pixi env for playwright.
# usage: scripts/click_check.sh http://localhost:8464 [--cookie NAME=VALUE] [--session NID] [--topic TID] [--actions]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
exec pixi run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/click_check.py" "$@"
