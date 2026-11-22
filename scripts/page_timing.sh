#!/usr/bin/env bash
# Page load timing (TTFB, first paint, transcript visible, scroll jump) against a running autologin hub.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
exec pixi run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/page_timing.py" "$@"
