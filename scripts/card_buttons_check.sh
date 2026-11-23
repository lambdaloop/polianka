#!/usr/bin/env bash
# Phone-width ask/Start/access/action card button check (see card_buttons_check.py). Uses the polianka checkout's pixi env for playwright.
# usage: scripts/card_buttons_check.sh http://localhost:8475 NID OUT_DIR [--widths 390,360] [--cards a_1,a_2]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/card_buttons_check.py" "$@"
