#!/usr/bin/env bash
# Live UI checks against the running hub (outside the session sandbox: sessions can't reach 8442).
# usage: scripts/live_ui_check.sh [OUT_DIR] [extra args for live_ui_check.py]
# Mints a 1 h login cookie through an rpc into the running node, then runs scripts/live_ui_check.py.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
OUT=${1:-$ROOT/var/live_ui_check}; shift || true
UNIT_ENV=$(systemctl --user show -p Environment polianka-elixir 2>/dev/null || true)
DATA=$(sed -n 's/.*POLIANKA_DATA=\([^ ]*\).*/\1/p' <<<"$UNIT_ENV" | tail -1)
PORT=$(sed -n 's/.*POLIANKA_PORT=\([^ ]*\).*/\1/p' <<<"$UNIT_ENV" | tail -1)
DATA=${DATA:-$ROOT/var/data}; PORT=${PORT:-8442}
export RELEASE_COOKIE="$(cat "$DATA/cookie")"
CK=$(var/releases/current/bin/polianka rpc "Code.eval_file(\"$ROOT/scripts/mint_cookie.exs\")" | sed -n 's/^COOKIE=//p' | tail -1)
[ -n "$CK" ] || { echo "could not mint a login cookie" >&2; exit 2; }
PY=/groups/karashchuk/home/karashchukl/projects/pi/polianka/hub/.pixi/envs/default/bin/python
PE_COOKIE="_polianka_elixir=$CK" exec "$PY" scripts/live_ui_check.py "http://127.0.0.1:$PORT" "$OUT" "$@"
