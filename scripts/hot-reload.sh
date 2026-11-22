#!/usr/bin/env bash
# Hot reload: build a release, switch var/releases/current to it, and load the changed modules into the
# running node without a restart. Falls back to scripts/restart.sh when a live load is not safe:
# dependencies, runtime config, vm.args/env.sh or ERTS changed, or scripts/hot_load.exs refuses a module
# (application callback, supervisors, process modules whose @vsn changed, old code still running).
# Usage: scripts/hot-reload.sh [--no-restart] [--check]
#   --no-restart  print why a restart is needed and exit 3 instead of restarting
#   --check       build and compare only; load nothing
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
REQ_NS=$(date +%s%N)
export MIX_ENV=prod; unset MIX_BUILD_ROOT   # the release is always the prod build (deploy.sh picks its build dir)
export PATH="$ROOT/.pixi/envs/default/bin:$PATH" MIX_HOME="$ROOT/var/mix" HEX_HOME="$ROOT/var/hex"
no_restart=0 check=0
for a in "$@"; do
  case "$a" in
    --no-restart) no_restart=1 ;;
    --check) check=1 ;;
    *) echo "unknown option $a" >&2; exit 2 ;;
  esac
done
log() { echo "[hot-reload $(date -u +%H:%M:%SZ)] $*" | tee -a "$ROOT/var/hot-reload.log"; }

# One run at a time, and a run that waited for the lock is dropped when the run it waited for started building after it was
# requested (that build already contains this request's change): N requests queued behind one build cost one more run, not N.
. "$ROOT/scripts/build-env.sh"
pe_lock || exit 1
MARK="$(dirname "$PE_LOCK")/.hot-reload-last-ok"
if [ $check = 0 ] && [ -s "$MARK" ] && [ "$(cat "$MARK")" -gt "$REQ_NS" ] 2>/dev/null; then
  log "covered by a run that started after this request: nothing to do"; exit 0
fi
START_NS=$(date +%s%N)
trap 'rc=$?; if [ $rc = 0 ] && [ $check = 0 ]; then echo "$START_NS" > "$MARK"; fi' EXIT

# The unit's data dir (a drop-in such as the cutover's overrides the unit file): the node's cookie lives there.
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
export RELEASE_COOKIE="$(cat "$DATA/cookie")"

rpc() { "$ROOT/var/releases/current/bin/polianka" rpc "$1"; }

# What the node runs now (not what `current` points at: a release may be switched in without a restart).
old_lib=$(rpc 'IO.puts(:code.lib_dir(:polianka))' | tail -1)
case "$old_lib" in /*) ;; *) echo "node not reachable over rpc: $old_lib" >&2; exit 1 ;; esac
OLD=$(cd "$old_lib/../.." && pwd)
log "running release: $OLD"

# Asset fast path: when nothing but priv/static differs from the running release (its .src-fingerprint matches the tree), copy
# the changed files into the running release (atomic renames, `current` is that release so a restart serves them too) and tell
# the open pages: no build, no restart, no module load.
app_dir() { basename "$(ls -d "$1"/lib/polianka-*)"; }
if [ -s "$OLD/.src-fingerprint" ] && [ "$(readlink -f "$ROOT/var/releases/current")" = "$OLD" ] \
   && [ "$(pe_src_fp)" = "$(cat "$OLD/.src-fingerprint")" ]; then
  src="$ROOT/priv/static" dst="$OLD/lib/$(app_dir "$OLD")/priv/static" files=()
  while IFS= read -r f; do
    cmp -s "$src/$f" "$dst/$f" 2>/dev/null && continue
    files+=("$f")
    [ $check = 1 ] && continue
    mkdir -p "$(dirname "$dst/$f")"; cp "$src/$f" "$dst/.$$.tmp" && mv -T "$dst/.$$.tmp" "$dst/$f"
  done < <(cd "$src" && find . -type f -printf '%P\n' | sort)
  while IFS= read -r f; do   # files removed from the tree
    [ -e "$src/$f" ] && continue
    files+=("$f"); [ $check = 1 ] || rm -f "$dst/$f"
  done < <(cd "$dst" && find . -type f -printf '%P\n' | sort)
  if [ ${#files[@]} = 0 ]; then log "nothing to load"; exit 0; fi
  if [ $check = 1 ]; then log "check only: asset fast path would copy: ${files[*]}"; exit 0; fi
  list=$(printf '"%s",' "${files[@]}"); list="[${list%,}]"
  out=$(rpc "IO.puts(length(PoliankaWeb.Assets.changed($list)))" 2>&1 | tail -1) || true
  log "asset fast path: ${#files[@]} file(s): ${files[*]}; pages told: $out"
  exit 0
fi

PE_DEPLOY_MODE=systemd scripts/deploy.sh >/dev/null
NEW=$(readlink -f "$ROOT/var/releases/current")
log "built release:   $NEW"
if [ $check = 1 ]; then ln -sfn "$OLD" "$ROOT/var/releases/current.tmp" && mv -T "$ROOT/var/releases/current.tmp" "$ROOT/var/releases/current"; fi  # --check leaves current alone

restart_reasons=()
# sys.config term with every list sorted: the compile-env list order varies between builds
# byte-equal files need no erl boot (about 1 s each); otherwise ONE boot compares both normalised terms
same_config() {
  cmp -s "$1" "$2" && return 0
  erl -noshell -eval 'N=fun F(L) when is_list(L)->lists:sort([F(X)||X<-L]);F(T) when is_tuple(T)->list_to_tuple([F(X)||X<-tuple_to_list(T)]);F(M) when is_map(M)->maps:map(fun(_,V)->F(V) end,M);F(X)->X end,Rd=fun(F)->{ok,[T]}=file:consult(F),N(T) end,[A,B]=init:get_plain_arguments(),case Rd(A)=:=Rd(B) of true->halt(0);false->halt(1) end.' -extra "$1" "$2"
}
deps() { ls "$1/lib" | grep -v '^polianka-' | sort; }
if [ "$(deps "$OLD")" != "$(deps "$NEW")" ]; then restart_reasons+=("dependencies changed"); fi
for f in sys.config runtime.exs vm.args env.sh; do
  o=$(ls "$OLD"/releases/*/"$f" 2>/dev/null | head -1) n=$(ls "$NEW"/releases/*/"$f" 2>/dev/null | head -1)
  if [ "$f" = sys.config ]; then same_config "$o" "$n" && continue; elif cmp -s "$o" "$n"; then continue; fi
  restart_reasons+=("releases/$f changed")
done
if [ "$(ls -d "$OLD"/erts-* | xargs -n1 basename)" != "$(ls -d "$NEW"/erts-* | xargs -n1 basename)" ]; then restart_reasons+=("ERTS changed"); fi

old_ebin="$OLD/lib/$(app_dir "$OLD")/ebin" new_ebin="$NEW/lib/$(app_dir "$NEW")/ebin"
mods=()
for b in "$new_ebin"/*.beam; do
  m=$(basename "$b" .beam)
  cmp -s "$b" "$old_ebin/$m.beam" || mods+=("$m")
done
priv_changed=$(diff -rq "$OLD/lib/$(app_dir "$OLD")/priv" "$NEW/lib/$(app_dir "$NEW")/priv" >/dev/null 2>&1 && echo no || echo yes)
log "changed modules (${#mods[@]}): ${mods[*]:-none}; priv changed: $priv_changed"

restart() {
  log "restart needed: $*"
  if [ $no_restart = 1 ] || [ $check = 1 ]; then exit 3; fi
  exec "$ROOT/scripts/restart.sh"
}
if [ ${#restart_reasons[@]} -gt 0 ]; then restart "${restart_reasons[*]}"; fi
if [ ${#mods[@]} = 0 ] && [ "$priv_changed" = no ]; then log "nothing to load"; exit 0; fi

list=""; [ ${#mods[@]} -gt 0 ] && list=$(printf '"%s",' "${mods[@]}"); list="[${list%,}]"
apply=true; [ $check = 1 ] && apply=false
out=$(rpc "IO.inspect(elem(Code.eval_string(File.read!(\"$ROOT/scripts/hot_load.exs\"), new_ebin: ~c\"$new_ebin\", mods: $list, apply: $apply), 0), limit: :infinity, width: :infinity)" | tail -1)
log "node: $out"
case "$out" in
  "{:ok, "*) if [ $check = 1 ]; then log "check only: these would load live"; exit 0; else log "loaded live, no restart"; fi ;;
  "{:restart, "*) restart "$out" ;;
  *) echo "unexpected answer from the node: $out" >&2; exit 1 ;;
esac
# a release switched in by the load serves priv/ from its own dir: forget the cached asset hashes and tell the open pages
[ "$priv_changed" = yes ] && { rpc 'PoliankaWeb.Assets.changed(:all)' >/dev/null 2>&1 || true; }
curl -fsS --max-time 5 "http://127.0.0.1:$(unit_env POLIANKA_PORT)/health" >/dev/null && log "healthy"
