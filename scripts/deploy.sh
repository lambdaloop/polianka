#!/usr/bin/env bash
# Build a release, copy it to var/releases/<sha>-<time>, switch var/releases/current.
# Default (PE_DEPLOY_MODE=systemd): the unit restart is a separate step. PE_DEPLOY_MODE=direct
# stops the old node and starts a detached one (no systemd).
# Running from a copy keeps rebuilds clear of NFS "busy" files held by the live node.
# PE_DEPLOY_MODE=build builds and copies the release only (no switch): prewarms the local build, used by tests.
# The build and the releases live on node-local disk (scripts/build-env.sh); var/releases/current stays here and points at the copy.
# Refuses (exit 5, nothing built) when the checkout has changed tracked files or untracked source files: the release is named
# by HEAD, so it must be exactly HEAD. The release dir is <short sha>-<time> and holds .commit (the full sha).
# Usage: scripts/deploy.sh [commit]   (default: the main branch tip). The commit must be on main; the checkout is detached at it.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
. "$ROOT/scripts/build-env.sh"
pe_lock
case "${1:-}" in -*) echo "usage: deploy.sh [commit]" >&2; exit 2 ;; esac
pe_refuse_if_dirty || exit 5
PE_SHA=$(pe_resolve_commit "${1:-}") || exit 5
pe_detach_at "$PE_SHA" || exit 5
trap 'pe_reattach_main "$PE_SHA"' EXIT
[ -n "$PE_LOCAL" ] && export MIX_BUILD_ROOT="$PE_LOCAL/_build"
export PATH="$ROOT/.pixi/envs/default/bin:$PATH" MIX_HOME="$ROOT/var/mix" HEX_HOME="$ROOT/var/hex"
: "${POLIANKA_ROLE:=core,edge}" "${POLIANKA_PORT:=8452}" "${POLIANKA_DATA:=$ROOT/var/data}"
export POLIANKA_ROLE POLIANKA_PORT POLIANKA_DATA PE_ROOT="$ROOT" POLIANKA_USERS_DB="${POLIANKA_USERS_DB:-$ROOT/var/import/hub.db}"
# rel/env.sh.eex reads the same 0600 cookie file; export it too so older releases can be stopped
if [ ! -s "$POLIANKA_DATA/cookie" ]; then mkdir -p "$POLIANKA_DATA"; (umask 077; head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$POLIANKA_DATA/cookie"); fi
export RELEASE_COOKIE="$(cat "$POLIANKA_DATA/cookie")"
# Landlock wrapper used by sandboxed sessions (priv/bin is not in git)
make -s -C native/polianka_exec
src_fp=$(pe_src_fp)   # before the build: a tree that changes meanwhile then mismatches, which only costs the fast path
MIX_ENV=prod mix release --overwrite --quiet
# A change that landed during the build would be in the release under HEAD's name: refuse before anything is copied.
pe_refuse_if_dirty || exit 5
rel="$PE_RELEASES/$(git rev-parse --short HEAD)-$(date +%Y%m%d%H%M%S)"
mkdir -p "$(dirname "$rel")" "$ROOT/var/releases"
cp -r "${MIX_BUILD_ROOT:-_build}/prod/rel/polianka" "$rel"
echo "$src_fp" > "$rel/.src-fingerprint"
git rev-parse HEAD > "$rel/.commit"
# Boot check before anything points at the new release: the NIFs (crypto, exqlite) must load with the
# release's own env.sh. A release that cannot load them never becomes current.
bc_data=$(mktemp -d)
if ! out=$(cd "$bc_data" && env -u PE_ROOT -u LD_LIBRARY_PATH -u RELEASE_COOKIE POLIANKA_DATA="$bc_data" "$rel/bin/polianka" eval \
    '_ = :crypto.hash(:sha256, "x"); {:ok, db} = Exqlite.Sqlite3.open(":memory:"); :ok = Exqlite.Sqlite3.close(db); IO.puts("boot-check-ok")' 2>&1) \
    || ! grep -q boot-check-ok <<<"$out"; then
  echo "boot check failed for $rel, not switching:" >&2; echo "$out" | tail -20 >&2
  rm -rf "$rel" "$bc_data"; exit 4
fi
rm -rf "$bc_data"
old="$ROOT/var/releases/current"
# Local releases: keep the newest 8, the current and previous one, and the one the node booted from (it still serves priv/ files).
prune_local() {
  [ -n "$PE_LOCAL" ] || return 0
  local keep="" pid d n=0 run
  pid=$(systemctl --user show polianka-elixir -p MainPID --value 2>/dev/null || echo 0)
  run=$(readlink -f "/proc/$pid/exe" 2>/dev/null | sed -n 's#^\(.*\)/erts-[^/]*/bin/.*$#\1#p' || true)
  keep="$run $(readlink -f "$old" 2>/dev/null || true) $(readlink -f "$old.prev" 2>/dev/null || true) $rel"
  [ -n "$run" ] || n=-7   # booted release unknown: keep 7 more
  while IFS= read -r d; do
    d="${d%/}"; case " $keep " in *" $d "*) continue;; esac
    n=$((n+1)); [ "$n" -le 8 ] && continue
    rm -rf "$d" 2>/dev/null || true
  done < <(ls -1dt "$PE_RELEASES"/*/ 2>/dev/null)
}
if [ "${PE_DEPLOY_MODE:-systemd}" = build ]; then echo "built: $rel"; exit 0; fi
if [ "${PE_DEPLOY_MODE:-systemd}" = systemd ]; then
  # The node runs as the systemd user unit polianka-elixir (rel/polianka-elixir.service);
  # switch the release and let systemd restart it. A node started from here would die
  # with the caller's sandbox.
  prev=$(readlink -f "$old" 2>/dev/null || true)
  ln -sfn "$rel" "$old.new" && mv -T "$old.new" "$old"
  if [ -n "$prev" ] && [ "$prev" != "$rel" ]; then ln -sfn "$prev" "$old.prev"; fi
  prune_local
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
