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
export MIX_ENV=prod; unset MIX_BUILD_ROOT   # the release is always the prod build in _build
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

PE_DEPLOY_MODE=systemd scripts/deploy.sh >/dev/null
NEW=$(readlink -f "$ROOT/var/releases/current")
log "built release:   $NEW"
if [ $check = 1 ]; then ln -sfn "$OLD" "$ROOT/var/releases/current.tmp" && mv -T "$ROOT/var/releases/current.tmp" "$ROOT/var/releases/current"; fi  # --check leaves current alone

restart_reasons=()
# sys.config term with every list sorted: the compile-env list order varies between builds
norm() { erl -noshell -eval 'N=fun F(L) when is_list(L)->lists:sort([F(X)||X<-L]);F(T) when is_tuple(T)->list_to_tuple([F(X)||X<-tuple_to_list(T)]);F(M) when is_map(M)->maps:map(fun(_,V)->F(V) end,M);F(X)->X end,{ok,[T]}=file:consult(hd(init:get_plain_arguments())),io:format("~p~n",[N(T)]),halt().' -extra "$1"; }
same_config() { [ "$(norm "$1")" = "$(norm "$2")" ]; }
app_dir() { basename "$(ls -d "$1"/lib/polianka-*)"; }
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
curl -fsS --max-time 5 "http://127.0.0.1:$(unit_env POLIANKA_PORT)/health" >/dev/null && log "healthy"
