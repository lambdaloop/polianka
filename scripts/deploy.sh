#!/usr/bin/env bash
# Build a release, copy it to var/releases/<sha>-<time>, switch var/releases/current.
# Default (PE_DEPLOY_MODE=systemd): the unit restart is a separate step. PE_DEPLOY_MODE=direct
# stops the old node and starts a detached one (no systemd).
# Running from a copy keeps rebuilds clear of NFS "busy" files held by the live node.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
export PATH="$ROOT/.pixi/envs/default/bin:$PATH" MIX_HOME="$ROOT/var/mix" HEX_HOME="$ROOT/var/hex"
: "${POLIANKA_ROLE:=core,edge}" "${POLIANKA_PORT:=8452}" "${POLIANKA_DATA:=$ROOT/var/data}"
export POLIANKA_ROLE POLIANKA_PORT POLIANKA_DATA PE_ROOT="$ROOT" POLIANKA_USERS_DB="${POLIANKA_USERS_DB:-$ROOT/var/import/hub.db}"
# rel/env.sh.eex reads the same 0600 cookie file; export it too so older releases can be stopped
if [ ! -s "$POLIANKA_DATA/cookie" ]; then mkdir -p "$POLIANKA_DATA"; (umask 077; head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$POLIANKA_DATA/cookie"); fi
export RELEASE_COOKIE="$(cat "$POLIANKA_DATA/cookie")"
# Landlock wrapper used by sandboxed sessions (priv/bin is not in git)
make -s -C native/polianka_exec
MIX_ENV=prod mix release --overwrite --quiet
rel="$ROOT/var/releases/$(git rev-parse --short HEAD)$(git diff --quiet || echo -dirty)-$(date +%Y%m%d%H%M%S)"
mkdir -p "$(dirname "$rel")"
cp -r _build/prod/rel/polianka "$rel"
old="$ROOT/var/releases/current"
if [ "${PE_DEPLOY_MODE:-systemd}" = systemd ]; then
  # The node runs as the systemd user unit polianka-elixir (rel/polianka-elixir.service);
  # switch the release and let systemd restart it. A node started from here would die
  # with the caller's sandbox.
  ln -sfn "$rel" "$old.new" && mv -T "$old.new" "$old"
  echo "switched: $rel"
  echo "restart with: systemctl --user restart polianka-elixir"
  exit 0
fi
oldpid=$(ss -ltnpH "sport = :$POLIANKA_PORT" 2>/dev/null | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2 || true)
if [ -x "$old/bin/polianka" ]; then "$old/bin/polianka" stop >/dev/null 2>&1 || true; fi
if [ -n "$oldpid" ]; then
  for _ in $(seq 1 50); do kill -0 "$oldpid" 2>/dev/null || break; sleep 0.2; done
  if kill -0 "$oldpid" 2>/dev/null; then echo "old node $oldpid did not stop, sending TERM" >&2; kill "$oldpid"; sleep 2; fi
  if kill -0 "$oldpid" 2>/dev/null; then echo "old node $oldpid still up" >&2; exit 1; fi
fi
ln -sfn "$rel" "$old.new" && mv -T "$old.new" "$old"
setsid -f "$old/bin/polianka" daemon
for _ in $(seq 1 60); do
  newpid=$(ss -ltnpH "sport = :$POLIANKA_PORT" 2>/dev/null | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2 || true)
  if [ -n "$newpid" ] && [ "$newpid" != "$oldpid" ] && curl -fsS "http://127.0.0.1:$POLIANKA_PORT/health" >/dev/null 2>&1; then echo "up: $rel (pid $newpid)"; exit 0; fi
  sleep 0.5
done
echo "health check failed: $rel" >&2; exit 1
