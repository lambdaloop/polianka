#!/usr/bin/env bash
# Broken-image count for hub pages (see broken_images.py). Uses the polianka checkout's pixi env for playwright.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
exec pixi run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/broken_images.py" "$@"
