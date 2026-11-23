#!/usr/bin/env bash
# Browser checks (drafts) against a running Elixir hub with autologin. Uses this repo's pixi `web` env for playwright.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$here/../pixi.toml" -e web python "$here/web_checks.py" "$@"
