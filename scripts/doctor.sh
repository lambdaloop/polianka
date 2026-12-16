#!/usr/bin/env bash
# scripts/doctor.sh [--no-systemd] [--quiet]: checks this machine for the hub and says how to fix what is missing.
# Read-only. One line per check: `ok|warn|FAIL <what>: <fix>`. Exit 1 when any check FAILs, else 0.
# Before an install it checks the platform, tools, port and dirs; once a release is installed it also checks the
# running hub and a pending first-account setup token. Environment: POLIANKA_PORT (8452), POLIANKA_DATA
# (<repo>/var/data), POLIANKA_JCODE_BIN, POLIANKA_TOPICS_DIR (default: bin/polianka-paths.sh).
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
. "$ROOT/bin/polianka-paths.sh"

NO_SYSTEMD=0 QUIET=0
for a in "$@"; do
  case "$a" in
    --no-systemd) NO_SYSTEMD=1 ;;
    --quiet) QUIET=1 ;;
    -h | --help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "doctor.sh: unknown flag $a" >&2; exit 2 ;;
  esac
done

PORT="${POLIANKA_PORT:-8452}"
DATA="${POLIANKA_DATA:-$ROOT/var/data}"
TOPICS="$(polianka_default_topics_dir)"
FAILS=0

ok() { [ "$QUIET" = 1 ] || echo "ok   $1"; }
warn() { echo "warn $1: $2"; }
fail() { echo "FAIL $1: $2"; FAILS=$((FAILS + 1)); }
have() { command -v "$1" >/dev/null 2>&1; }

# a dir is usable when it is writable, or when its nearest existing parent is
creatable() {
  local d=$1
  while [ ! -e "$d" ]; do d=$(dirname "$d"); done
  [ -d "$d" ] && [ -w "$d" ]
}

systemd_ok() { have systemctl && systemctl --user show-environment >/dev/null 2>&1; }
unit_active() { systemd_ok && systemctl --user is-active --quiet polianka-elixir 2>/dev/null; }

# platform: the pixi toolchain is linux-64 only (pixi.toml)
if [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; then ok "linux x86_64"
else fail "platform $(uname -s) $(uname -m)" "the toolchain (pixi.toml) is linux-64 only"; fi

for t in pixi git python3 flock curl; do
  if have "$t"; then ok "$t"; else
    case "$t" in
      pixi) fail pixi "install it: curl -fsSL https://pixi.sh/install.sh | bash" ;;
      *) fail "$t" "install $t with your package manager" ;;
    esac
  fi
done
have bwrap && ok bwrap || warn bwrap "install bubblewrap: sessions run without the sandbox otherwise"
have jq && ok jq || warn jq "install jq: bin/polianka-node uses it"
{ have nc || have socat; } && ok "nc or socat" || warn "nc or socat" "install one: topic node calls use it"

if systemd_ok; then ok "systemctl --user"
elif [ "$NO_SYSTEMD" = 1 ]; then warn "systemctl --user" "not reachable: the hub runs detached (--no-systemd) and will not restart on its own"
else fail "systemctl --user" "not reachable: log in with a systemd user session, or run with --no-systemd"; fi

if [ -n "${POLIANKA_JCODE_BIN:-}" ] && [ -x "$POLIANKA_JCODE_BIN" ]; then ok "jcode ($POLIANKA_JCODE_BIN)"
elif have jcode; then ok "jcode ($(command -v jcode))"
else warn jcode "not found: the hub runs but starts no sessions; build the fork with: (cd $ROOT/jcode && cargo build --release -p jcode), then put target/release/jcode on PATH or set POLIANKA_JCODE_BIN"; fi

if ! have ss; then warn "port $PORT" "cannot check (no ss)"
elif [ -z "$(ss -ltnH "sport = :$PORT" 2>/dev/null)" ]; then ok "port $PORT is free"
elif unit_active; then ok "port $PORT (held by polianka-elixir)"
else fail "port $PORT" "in use by another program: pick another with POLIANKA_PORT or --port"; fi

creatable "$DATA" && ok "data dir $DATA" || fail "data dir $DATA" "not writable: set POLIANKA_DATA or --data to a dir you own"
creatable "$TOPICS" && ok "topics dir $TOPICS" || fail "topics dir $TOPICS" "not writable: set POLIANKA_TOPICS_DIR to a local dir you own"

# after an install: the running hub
if [ -e "$ROOT/var/releases/current/bin/polianka" ]; then
  if [ "$NO_SYSTEMD" = 0 ]; then
    unit_active && ok "unit polianka-elixir active" || warn "unit polianka-elixir" "not active: systemctl --user start polianka-elixir; journalctl --user -u polianka-elixir"
  fi
  if have curl && curl -fsS -o /dev/null "http://127.0.0.1:$PORT/login" 2>/dev/null; then ok "hub answers on http://127.0.0.1:$PORT"
  else warn "hub" "http://127.0.0.1:$PORT/login does not answer"; fi
  if [ -s "$DATA/setup_token" ]; then
    warn "first account" "not created yet: open http://127.0.0.1:$PORT/login and paste the token from $DATA/setup_token"
  fi
fi

exit $((FAILS > 0))
