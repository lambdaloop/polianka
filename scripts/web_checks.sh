#!/usr/bin/env bash
# Browser checks (drafts) against a running Elixir hub with autologin. Uses the polianka checkout's pixi env for playwright.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
exec pixi run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/web_checks.py" "$@"
