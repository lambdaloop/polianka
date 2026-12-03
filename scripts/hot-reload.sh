#!/usr/bin/env bash
# Hot reload: build a release, switch var/releases/current to it, and load the changed modules into the
# running node without a restart. Falls back to scripts/restart.sh when a live load is not safe:
# dependencies, runtime config, vm.args/env.sh or ERTS changed, or scripts/hot_load.exs refuses a module
# (application callback, supervisors, process modules whose @vsn changed, old code still running).
# After a live load it watches the node for --watch-seconds (default 20): crash reports and Logger errors
# (Polianka.HotLoad.Watch, decided by Polianka.HotLoad.Decide.watch_verdict/4) and /health. A BadFunctionError
# (stale closure), KeyError/BadStruct (old state shape), undef in a loaded module, a failed health probe or a burst
# of errors falls back to scripts/restart.sh (which rolls back to the previous release when that is unhealthy too).
# Every decision and its reason goes to var/hot-reload.log. A checkout with changed tracked or untracked source files is
# refused first (exit 5, the changed files are logged): a build would ship them under HEAD's name.
# Usage: scripts/hot-reload.sh [--no-restart] [--check] [--watch-seconds N] [--dry-run-watch EVENTS_FILE] [commit]
#   commit           the commit to load (default: the main branch tip). It must be on main; the checkout is detached at it.
#   --no-restart     print why a restart is needed and exit 3 instead of restarting
#   --check          build and compare only; load nothing
#   --watch-seconds  post-load watch window (0 = no watch)
#   --dry-run-watch  touch no node: run the post-load watch over EVENTS_FILE (lines "level<TAB>text"), health from
#                    HOT_RELOAD_SIM_HEALTH (true|false, default true); exit 0 = keep, 3 = would restart
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
REQ_NS=$(date +%s%N)
export MIX_ENV=prod; unset MIX_BUILD_ROOT   # the release is always the prod build (deploy.sh picks its build dir)
export PATH="$ROOT/.pixi/envs/default/bin:$PATH" MIX_HOME="$ROOT/var/mix" HEX_HOME="$ROOT/var/hex"
no_restart=0 check=0 watch_s=${HOT_RELOAD_WATCH_S:-20} dry_events="" WATCH_STEP=${HOT_RELOAD_WATCH_STEP:-2} ref=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-restart) no_restart=1 ;;
    --check) check=1 ;;
    --watch-seconds) watch_s=$2; shift ;;
    --dry-run-watch) dry_events=$2; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) ref=$1 ;;
  esac
  shift
done
HR_LOG=${HOT_RELOAD_LOG:-$ROOT/var/hot-reload.log}
log() { echo "[hot-reload $(date -u +%H:%M:%SZ)] $*" | tee -a "$HR_LOG"; }

restart() {
  log "restart needed: $*"
  if [ $no_restart = 1 ] || [ $check = 1 ] || [ -n "$dry_events" ]; then exit 3; fi
  # The restart stops the node that runs this script as an action (its output pipe goes away with it), so the
  # restart and its verdict run detached in restart-finish.sh: it writes the final healthy/failed line to this
  # log and, for an action, the result file the actions server reads after the node is back (POLIANKA_ACTION_RESULT).
  local res=${POLIANKA_ACTION_RESULT:-$ROOT/var/restart-result.$$.json}
  printf '{"state":"restarting","at":"%s"}\n' "$(date -u +%FT%TZ)" > "$res.tmp" && mv -f "$res.tmp" "$res"
  PE_RESTART_REF="${PE_SHA:-}" setsid -f bash "$ROOT/scripts/restart-finish.sh" "$HR_LOG" "$res" < /dev/null > /dev/null 2>&1
  local i
  for i in $(seq 1 300); do
    if grep -q '"state":"done"' "$res" 2>/dev/null; then
      if grep -q '"ok":true' "$res"; then echo "restarted: healthy"; exit 0; fi
      echo "restart failed: see $HR_LOG" >&2; exit 1
    fi
    sleep 1
  done
  echo "restart: no verdict after 300 s (see $HR_LOG)" >&2; exit 1
}

# Post-load watch: every WATCH_STEP s ask the node for its verdict (with our /health probe), restart on the first bad one.
watch_node() {
  local secs=$1 end=$((SECONDS + $1)) h v
  [ "$secs" -gt 0 ] || return 0
  log "post-load watch: ${secs}s (crash reports, Logger errors, /health)"
  while :; do
    sleep "$WATCH_STEP"
    h=$(probe_health); v=$(probe_verdict "$h")
    case "$v" in
      :ok) ;;
      *) restart "post-load watch: $v (health: $h)" ;;
    esac
    [ $SECONDS -ge $end ] && break
  done
  log "post-load watch: clean for ${secs}s"
}

if [ -n "$dry_events" ]; then
  # Script-level dry run of the watch: the real decision code (lib/polianka/hot_load/decide.ex) in a plain elixir VM.
  probe_health() { echo "${HOT_RELOAD_SIM_HEALTH:-true}"; }
  probe_verdict() {
    elixir -r "$ROOT/lib/polianka/hot_load/decide.ex" -e '
      [f, h] = System.argv()
      evs = for l <- File.read!(f) |> String.split("\n", trim: true), [lv, t] = String.split(l, "\t", parts: 2), do: {String.to_atom(lv), t}
      IO.inspect(Polianka.HotLoad.Decide.watch_verdict(evs, h == "true"), width: :infinity)' "$dry_events" "$1" 2>&1 | tail -1
  }
  log "dry run: post-load watch over $dry_events"
  watch_node "$watch_s"
  exit 0
fi

# One run at a time, and a run that waited for the lock is dropped when the run it waited for started building after it was
# requested (that build already contains this request's change): N requests queued behind one build cost one more run, not N.
. "$ROOT/scripts/build-env.sh"
if dirty=$(pe_dirty_report) && [ -n "$dirty" ]; then
  log "refused: checkout not clean, nothing built or loaded: $(echo "$dirty" | tr '\n' ' ')"; exit 5
fi
pe_lock || exit 1
PE_SHA=$(pe_resolve_commit "$ref") || { log "refused: ${ref:-the main branch tip} is not on main, nothing built or loaded"; exit 5; }
pe_detach_at "$PE_SHA" || { log "refused: could not check out $PE_SHA, nothing built or loaded"; exit 5; }
trap 'pe_reattach_main "$PE_SHA"' EXIT
MARK="$(dirname "$PE_LOCK")/.hot-reload-last-ok"
# Only a request for the main tip can be covered: a run that built the tip later says nothing about an explicit older commit.
if [ $check = 0 ] && [ -z "$ref" ] && [ -s "$MARK" ] && [ "$(cat "$MARK")" -gt "$REQ_NS" ] 2>/dev/null; then
  log "covered by a run that started after this request: nothing to do"; exit 0
fi
START_NS=$(date +%s%N)
trap 'rc=$?; if [ $rc = 0 ] && [ $check = 0 ]; then echo "$START_NS" > "$MARK"; fi; pe_reattach_main "$PE_SHA"' EXIT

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

# --check must leave the links exactly as they were: remember where both pointed
CUR0=$(readlink "$ROOT/var/releases/current" 2>/dev/null || true); PREV0=$(readlink "$ROOT/var/releases/current.prev" 2>/dev/null || true)
PE_DEPLOY_MODE=systemd scripts/deploy.sh "$PE_SHA" >/dev/null
NEW=$(readlink -f "$ROOT/var/releases/current")
log "built release:   $NEW"
if [ $check = 1 ]; then  # --check leaves current and current.prev alone
  if [ -n "$CUR0" ]; then ln -sfn "$CUR0" "$ROOT/var/releases/current.tmp" && mv -T "$ROOT/var/releases/current.tmp" "$ROOT/var/releases/current"; fi
  if [ -n "$PREV0" ]; then ln -sfn "$PREV0" "$ROOT/var/releases/current.tmp" && mv -T "$ROOT/var/releases/current.tmp" "$ROOT/var/releases/current.prev"; else rm -f "$ROOT/var/releases/current.prev"; fi
fi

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

if [ ${#restart_reasons[@]} -gt 0 ]; then restart "${restart_reasons[*]}"; fi
if [ ${#mods[@]} = 0 ] && [ "$priv_changed" = no ]; then log "nothing to load"; exit 0; fi

list=""; [ ${#mods[@]} -gt 0 ] && list=$(printf '"%s",' "${mods[@]}"); list="[${list%,}]"
apply=true; [ $check = 1 ] && apply=false
# struct keys the NEW release defines for the changed modules, from a separate VM (no apps started, no distribution):
# hot_load.exs refuses a struct whose keys changed while running processes still hold the old shape
new_structs=$("$NEW/bin/polianka" eval "IO.inspect(Map.new(for m <- $list, mod = String.to_atom(m), Code.ensure_loaded?(mod), function_exported?(mod, :__struct__, 0), do: {mod, mod.__struct__() |> Map.from_struct() |> Map.keys() |> Enum.sort()}), limit: :infinity, width: :infinity)" 2>/dev/null | tail -1) || true
case "$new_structs" in %\{*) ;; *) log "struct keys of the new release unknown ($new_structs): struct check skipped"; new_structs=nil ;; esac
ws=$watch_s; [ $check = 1 ] && ws=0
raw=$(rpc "IO.inspect(elem(Code.eval_string(File.read!(\"$ROOT/scripts/hot_load.exs\"), new_ebin: ~c\"$new_ebin\", mods: $list, apply: $apply, new_structs: $new_structs, watch_s: $ws), 0), limit: :infinity, width: :infinity)")
# the node's Logger lines (a removed export, say) reach this output too, in any order: they are warnings, not the answer
while IFS= read -r l; do case "$l" in "{:ok, "*|"{:restart, "*|"") ;; *) log "node warning: $l" ;; esac; done <<< "$raw"
out=$(printf '%s\n' "$raw" | grep -E '^\{:(ok|restart), ' | tail -1 || true)
[ -n "$out" ] || out=$(printf '%s\n' "$raw" | tail -1)
log "node: $out"
case "$out" in
  "{:ok, "*) if [ $check = 1 ]; then log "check only: these would load live"; exit 0; else log "loaded live, no restart"; fi ;;
  "{:restart, "*) restart "$out" ;;
  *) echo "unexpected answer from the node: $out" >&2; exit 1 ;;
esac
# a release switched in by the load serves priv/ from its own dir: forget the cached asset hashes and tell the open pages
[ "$priv_changed" = yes ] && { rpc 'PoliankaWeb.Assets.changed(:all)' >/dev/null 2>&1 || true; }
probe_health() {
  curl -fsS --max-time 5 "http://127.0.0.1:$(unit_env POLIANKA_PORT)/health" 2>/dev/null | grep -q '"ok":true' && echo true || echo false
}
probe_verdict() {
  local v
  v=$(rpc "IO.inspect(Polianka.HotLoad.Watch.verdict($1), width: :infinity)" 2>&1 | tail -1) || v='{:restart, ["node not reachable over rpc"]}'
  case "$v" in :ok|"{:restart, "*) echo "$v" ;; *) echo "{:restart, [\"unexpected watch answer: $v\"]}" ;; esac
}
watch_node "$watch_s"
log "healthy"
