#!/usr/bin/env bash
# Live UI checks against the running hub.
# usage: [PE_COOKIE=...] [PE_BASE=...] scripts/live_ui_check.sh [OUT_DIR] [extra args for live_ui_check.py]
# From a session: call the hub tool hub_view_cookie, then `export PE_COOKIE='<cookie>' PE_BASE='<base_url>'`
# (read-only, <=1 h). Without PE_COOKIE (host side, outside the sandbox) a cookie is minted through an rpc.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
OUT=${1:-$ROOT/var/live_ui_check}; shift || true
# playwright mkdtemp()s under TMPDIR; session sandboxes have a read-only /tmp (EROFS).
if [ -z "${TMPDIR:-}" ] || ! [ -w "$TMPDIR" ]; then
  if [ -w /tmp ] && mktemp -d -p /tmp >/dev/null 2>&1; then export TMPDIR=/tmp
  else export TMPDIR="$ROOT/var/tmp"; fi
fi
mkdir -p "$TMPDIR"
if [ -n "${PE_COOKIE:-}" ]; then
  BASE=${PE_BASE:-http://127.0.0.1:8442}
  case "$PE_COOKIE" in *=*) ;; *) PE_COOKIE="_polianka_elixir=$PE_COOKIE";; esac
else
  UNIT_ENV=$(systemctl --user show -p Environment polianka-elixir 2>/dev/null || true)
  DATA=$(sed -n 's/.*POLIANKA_DATA=\([^ ]*\).*/\1/p' <<<"$UNIT_ENV" | tail -1)
  PORT=$(sed -n 's/.*POLIANKA_PORT=\([^ ]*\).*/\1/p' <<<"$UNIT_ENV" | tail -1)
  DATA=${DATA:-$ROOT/var/data}; PORT=${PORT:-8442}
  export RELEASE_COOKIE="$(cat "$DATA/cookie")"
  CK=$(var/releases/current/bin/polianka rpc "Code.eval_file(\"$ROOT/scripts/mint_cookie.exs\")" | sed -n 's/^COOKIE=//p' | tail -1)
  [ -n "$CK" ] || { echo "no PE_COOKIE (call hub_view_cookie) and could not mint one via rpc" >&2; exit 2; }
  PE_COOKIE="_polianka_elixir=$CK"; BASE="http://127.0.0.1:$PORT"
fi
PY=${PY:-/groups/karashchuk/home/karashchukl/projects/pi/polianka/hub/.pixi/envs/default/bin/python}
PE_COOKIE="$PE_COOKIE" exec "$PY" scripts/live_ui_check.py "$BASE" "$OUT" "$@"
