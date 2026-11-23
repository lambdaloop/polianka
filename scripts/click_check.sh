#!/usr/bin/env bash
# Dead-click check for hub pages (see click_check.py). Uses this repo's pixi `web` env for playwright.
# usage: scripts/click_check.sh http://localhost:8464 [--cookie NAME=VALUE] [--session NID] [--topic TID] [--actions]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$here/../pixi.toml" -e web python "$here/click_check.py" "$@"
