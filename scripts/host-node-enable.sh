#!/usr/bin/env bash
# Switch the on-demand host node (docs/host-node.md) on or off for the live polianka node.
# Usage: scripts/host-node-enable.sh [check | enable | rollback]
#   check     (default) read-only. Exit 1 when a jcode process runs for this user or the hub is not ready for
#             the host node. Prints the state and exactly what enable would do.
#   enable    runs the check first, then writes ~/.config/polianka/host-node.env, runs bin/polianka-host ensure,
#             restarts the live node with scripts/restart.sh, checks health before and after, then waits up to
#             60 s for the core to see this machine's edge (<hostname -s>-host) as up.
#             restart.sh deploys main first when main differs from the running release.
#   rollback  removes the env file, stops the host node, restarts the live node and checks health.
# Exit: 0 done, 1 refused or failed, 2 usage. Test seams (throwaway core only, never set them for the live node):
#   POLIANKA_HOST_JCODE_MATCH  regex for jcode processes, matched on name, argv0 and args (default ^jcode|/jcode-supervisor/)
#   POLIANKA_HOST_RESTART      restart command (default scripts/restart.sh)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UNIT=polianka-elixir
UNIT_DIR="$HOME/.config/systemd/user"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/polianka"
ENV_FILE="$CONF_DIR/host-node.env"
TOKEN_FILE="$CONF_DIR/host-node.token"
HOST="$ROOT/bin/polianka-host"
RESTART="${POLIANKA_HOST_RESTART:-$ROOT/scripts/restart.sh}"
JCODE_MATCH="${POLIANKA_HOST_JCODE_MATCH:-^jcode|/jcode-supervisor/}"

say() { printf '%s\n' "$*"; }
die() { printf 'host-node-enable: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
usage: scripts/host-node-enable.sh [check | enable | rollback]
  check     read-only: refuses while a jcode runs; prints the state and what enable would do (default)
  enable    writes the host node env file, runs bin/polianka-host ensure, restarts the live node, health before/after
  rollback  removes the env file, stops the host node, restarts the live node, health before/after
EOF
}

# unit_env KEY: the value of the last Environment=KEY=... line in the live user unit and its drop-ins
unit_env() {
  local files=() f
  [ -f "$UNIT_DIR/$UNIT.service" ] && files+=("$UNIT_DIR/$UNIT.service")
  for f in "$UNIT_DIR/$UNIT.service.d/"*.conf; do
    [ -f "$f" ] && files+=("$f")
  done
  [ ${#files[@]} -gt 0 ] || return 0
  sed -n "s/^Environment=\"\{0,1\}$1=//p" "${files[@]}" | tail -1 | tr -d '"'
}

live_port() {
  local p
  p="$(unit_env POLIANKA_PORT)"
  echo "${p:-8452}"
}

# health LABEL: one health line for the live node; 1 when it is not ok
health() {
  local url="http://127.0.0.1:$(live_port)/health" out
  if out="$(curl -fsS --max-time 3 "$url" 2>/dev/null)" && grep -q '"ok":true' <<<"$out"; then
    say "health $1: ok $url ${out:0:120}"
    return 0
  fi
  say "health $1: NOT ok $url"
  return 1
}

# jcode_procs: this user's jcode processes (name or argv0 matches JCODE_MATCH, or a jcode-supervisor beam)
jcode_procs() {
  local pid comm args arg0
  ps -u "$(id -u)" -o pid=,comm=,args= | while read -r pid comm args; do
    [ "$pid" = "$$" ] && continue
    arg0="${args%% *}"
    arg0="${arg0##*/}"
    if [[ $comm =~ $JCODE_MATCH || $arg0 =~ $JCODE_MATCH || $args =~ $JCODE_MATCH ]]; then
      printf '%s %s %s\n' "$pid" "$comm" "${args:0:100}"
    fi
  done
}

# blockers: one line per reason enable must not run (empty when clear)
blockers() {
  local procs
  procs="$(jcode_procs)"
  if [ -n "$procs" ]; then
    echo "jcode still running (stop it first, then run check again):"
    sed 's/^/    /' <<<"$procs"
  fi
  case "$(unit_env POLIANKA_REMOTE_EDGES)" in
    1|true) ;;
    *) echo "hub not ready: the live unit lacks Environment=POLIANKA_REMOTE_EDGES=1 (add it in a drop-in under $UNIT_DIR/$UNIT.service.d/ and restart the live node, docs/host-node.md step 1)" ;;
  esac
  if [ ! -s "$TOKEN_FILE" ]; then
    echo "hub not ready: no host token at $TOKEN_FILE (save the paired token there, mode 0600, docs/host-node.md step 2)"
  fi
}

# write_env_text: the env file for the host node, pointing at the live node's port
# the core's view of this machine's edge (name = <hostname -s>-host, the default in bin/polianka-host)
edge_state() {
  local name out
  name="$(hostname -s)-host"
  out="$("$ROOT/scripts/rehearsal/rpc.sh" "case Map.get(Polianka.EdgeLink.Core.edges(), \"$name\") do %{up: true} -> IO.puts(\"EDGE up\"); _ -> IO.puts(\"EDGE down\") end" 2>/dev/null | tail -n 1)" || true
  case "$out" in
    "EDGE up") echo up ;;
    "EDGE down") echo down ;;
    *) echo unknown ;;
  esac
}

write_env_text() {
  cat <<EOF
# written by scripts/host-node-enable.sh enable (docs/host-node.md); rollback removes this file
POLIANKA_CORE_URL=ws://127.0.0.1:$(live_port)/ws/edge
POLIANKA_EDGE_TOKEN_FILE=$TOKEN_FILE
EOF
}

check() {
  local problems host_state
  say "host node check (read-only)"
  say "  live unit:       $UNIT_DIR/$UNIT.service (port $(live_port))"
  health "now" || true
  host_state="$("$HOST" status 2>/dev/null || true)"
  say "  host node:       ${host_state:-unknown}"
  say "  core edge:        $(edge_state) ($(hostname -s)-host, as the core sees it)"
  if [ -f "$ENV_FILE" ]; then
    say "  env file:        present ($ENV_FILE), keys: $(sed -n 's/^\(POLIANKA_[A-Z_]*\)=.*/\1/p' "$ENV_FILE" | tr '\n' ' ')"
  else
    say "  env file:        absent ($ENV_FILE)"
  fi
  problems="$(blockers)"
  if [ -n "$problems" ]; then
    say "  blockers:"
    sed 's/^/    /' <<<"$problems"
    say "verdict: refused, enable will not run"
    return 1
  fi
  say "verdict: clear to enable"
  say "enable would:"
  say "  1. write $ENV_FILE (mode 600):"
  write_env_text | sed 's/^/       /'
  say "  2. run $HOST ensure (starts node polianka-host-$(id -u)@127.0.0.1)"
  say "  3. restart the live node: $RESTART (deploys main first when main differs from the running release)"
  say "  4. health check before and after"
}

enable() {
  local problems prev="" had_env=0 tmp
  problems="$(blockers)"
  if [ -n "$problems" ]; then
    sed 's/^/  /' <<<"$problems" >&2
    die "enable refused (see above); nothing was changed"
  fi
  health before || die "live node is not healthy before enable; not touching it"
  mkdir -p "$CONF_DIR"
  if [ -f "$ENV_FILE" ]; then had_env=1; prev="$(cat "$ENV_FILE")"; fi
  tmp="$ENV_FILE.tmp.$$"
  (umask 077; write_env_text >"$tmp")
  chmod 600 "$tmp"
  mv -f "$tmp" "$ENV_FILE"
  say "wrote $ENV_FILE"

  if ! "$HOST" ensure; then
    if [ "$had_env" = 1 ]; then printf '%s\n' "$prev" >"$ENV_FILE"; else rm -f "$ENV_FILE"; fi
    "$HOST" stop >/dev/null 2>&1 || true
    die "bin/polianka-host ensure failed: env file put back, live node not restarted"
  fi

  if ! "$RESTART"; then
    die "live restart failed (restart.sh tried its own release rollback); the env file is kept, run: scripts/host-node-enable.sh rollback"
  fi
  health after || die "live node is not healthy after the restart; run: scripts/host-node-enable.sh rollback"
  local deadline=$((SECONDS + 60)) edge=unknown
  say "waiting up to 60 s for the core to see edge $(hostname -s)-host"
  while :; do
    edge="$(edge_state)"
    [ "$edge" = up ] && break
    ((SECONDS < deadline)) || break
    sleep 3
  done
  [ "$edge" = up ] || die "the core does not see edge $(hostname -s)-host as up (state: $edge); check the core log, then run: scripts/host-node-enable.sh rollback"
  say "core sees edge $(hostname -s)-host: up"
  say "enabled: host node $("$HOST" status 2>/dev/null || echo unknown) (the count is jcode runs linked to the node, 0 until a jcode uses it)"
}

rollback() {
  local n
  n="$(jcode_procs | wc -l)"
  if [ "$n" -gt 0 ]; then say "warning: $n jcode process(es) still running; rollback does not wait for them"; fi
  health before || true
  if [ -f "$ENV_FILE" ]; then rm -f "$ENV_FILE"; say "removed $ENV_FILE"; else say "env file already absent"; fi
  "$HOST" stop || say "warning: bin/polianka-host stop failed; the host node may still be up"
  say "host node: $("$HOST" status 2>/dev/null || echo unknown)"
  if ! "$RESTART"; then die "live restart failed (restart.sh tried its own release rollback); check with: scripts/restart.sh --check"; fi
  health after || die "live node is not healthy after the restart"
  say "rolled back"
}

case "${1:-check}" in
  check) check ;;
  enable) enable ;;
  rollback) rollback ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
