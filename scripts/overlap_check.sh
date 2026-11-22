#!/usr/bin/env bash
# Text-overlap and raw-term check for hub pages (see overlap_check.py). Uses the polianka checkout's pixi env for playwright.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${POLIANKA_REPO:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}"
exec pixi run --quiet --manifest-path "$repo/hub/pyproject.toml" python "$here/overlap_check.py" "$@"
