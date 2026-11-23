#!/usr/bin/env bash
# Broken-image count for hub pages (see broken_images.py). Uses this repo's pixi `web` env for playwright.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$here/../pixi.toml" -e web python "$here/broken_images.py" "$@"
