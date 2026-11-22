#!/usr/bin/env bash
# rpc.sh 'ELIXIR EXPR' : evaluate an expression in the running polianka-elixir node
# (same cookie lookup as scripts/hot-reload.sh). Read-only by itself; what it does is the expression.
set -euo pipefail
ROOT=${POLIANKA_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}
# a lane worktree (var/wt/<lane>) uses the main checkout's release and data
case "$ROOT" in */var/wt/*) ROOT=${ROOT%%/var/wt/*} ;; esac
unit_env() {
  local k=$1 v out="" f
  for f in "$ROOT/rel/polianka-elixir.service" "$HOME"/.config/systemd/user/polianka-elixir.service.d/*.conf; do
    [ -f "$f" ] || continue
    v=$(sed -n "s/^Environment=\"\{0,1\}$k=\([^\"]*\)\"\{0,1\}\$/\1/p" "$f" | tail -1)
    [ -n "$v" ] && out=$v
  done
  echo "$out"
}
DATA=$(unit_env POLIANKA_DATA); DATA=${DATA:-$ROOT/var/data}
RELEASE_COOKIE="$(cat "$DATA/cookie")"
export RELEASE_COOKIE
exec "$ROOT/var/releases/current/bin/polianka" rpc "$1"
