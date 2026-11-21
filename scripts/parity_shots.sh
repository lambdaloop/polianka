#!/usr/bin/env bash
# Parity screenshots, TS hub vs Elixir node. Needs the polianka checkout (POLIANKA_REPO) for its shots tool and pixi env.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
mkdir -p /tmp/pe-shot/pylive
[ -e /tmp/pe-shot/pylive/hub.db ] || ln -s "$here/../var/import/hub.db" /tmp/pe-shot/pylive/hub.db
export POLIANKA_SHOTS_LIVE_DIR=/tmp/pe-shot/pylive
exec pixi run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/parity_shots.py" "$@"
