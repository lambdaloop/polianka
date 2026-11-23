#!/usr/bin/env bash
# Page load timing (TTFB, first paint, transcript visible, scroll jump) against a running autologin hub.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pixi="$(command -v pixi || echo "$HOME/.pixi/bin/pixi")"
exec "$pixi" run --quiet --manifest-path "$here/../pixi.toml" -e web python "$here/page_timing.py" "$@"
