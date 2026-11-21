#!/usr/bin/env bash
# Build a release, copy it to var/releases/<sha>-<time>, switch var/releases/current, restart.
# Running from a copy keeps rebuilds clear of NFS "busy" files held by the live node.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
export PATH="$ROOT/.pixi/envs/default/bin:$PATH" MIX_HOME="$ROOT/var/mix" HEX_HOME="$ROOT/var/hex"
: "${POLIANKA_ROLE:=core,edge}" "${POLIANKA_PORT:=8452}" "${POLIANKA_DATA:=$ROOT/var/data}"
export POLIANKA_ROLE POLIANKA_PORT POLIANKA_DATA PE_ROOT="$ROOT" POLIANKA_USERS_DB="${POLIANKA_USERS_DB:-$ROOT/var/import/hub.db}"
export RELEASE_COOKIE="${RELEASE_COOKIE:-$(cat "$POLIANKA_DATA/cookie" 2>/dev/null || (mkdir -p "$POLIANKA_DATA"; head -c 24 /dev/urandom | base64 | tr -d '/+=' | tee "$POLIANKA_DATA/cookie"))}"
MIX_ENV=prod mix release --overwrite --quiet
rel="$ROOT/var/releases/$(git rev-parse --short HEAD)$(git diff --quiet || echo -dirty)-$(date +%Y%m%d%H%M%S)"
mkdir -p "$(dirname "$rel")"
cp -r _build/prod/rel/polianka "$rel"
old="$ROOT/var/releases/current"
if [ -x "$old/bin/polianka" ] && "$old/bin/polianka" pid >/dev/null 2>&1; then
  "$old/bin/polianka" stop || true
  for _ in $(seq 1 50); do "$old/bin/polianka" pid >/dev/null 2>&1 || break; sleep 0.2; done
fi
ln -sfn "$rel" "$old.new" && mv -T "$old.new" "$old"
setsid -f "$old/bin/polianka" daemon
for _ in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:$POLIANKA_PORT/health" >/dev/null 2>&1; then echo "up: $rel"; exit 0; fi
  sleep 0.5
done
echo "health check failed: $rel" >&2; exit 1
