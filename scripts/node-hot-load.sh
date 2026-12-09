#!/usr/bin/env bash
# Hot load for topic nodes: every topic node that answers on its cli.sock gets the modules of release NEW that differ
# from the release it runs (topics/<id>/release, which a load rewrites), through the node's `hot_load` verb: the hub's
# own scripts/hot_load.exs runs inside the node, with the same refusals (supervisors, a changed @vsn, old code running).
# A node that needs a restart (dependencies, runtime config, ERTS, a refused module, or no hot_load verb yet, or a hot load that fails) is not
# loaded: it is marked pending in topics/<id>/follow.json and scripts/node-follow.sh moves it onto NEW when none of its
# sessions is live. A node that is down is never started from here (its next open starts var/releases/current, NEW).
# scripts/hot-reload.sh calls this before it loads the hub. Every decision goes to var/hot-reload.log.
# Usage: scripts/node-hot-load.sh [--check] NEW_RELEASE_DIR   (--check: decide only, load nothing)
# Environment: POLIANKA_TOPICS_DIR (default as bin/polianka-node), HOT_RELOAD_LOG, CALL_T (seconds per node, default 120).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
check=0
if [ "${1:-}" = --check ]; then check=1; shift; fi
NEW=$(readlink -f "${1:?usage: scripts/node-hot-load.sh [--check] NEW_RELEASE_DIR}")
TOPICS=${POLIANKA_TOPICS_DIR:-/nvme1/${USER:-$(id -un)}/polianka-data/topics}
HR_LOG=${HOT_RELOAD_LOG:-$ROOT/var/hot-reload.log}
log() { echo "[hot-reload $(date -u +%H:%M:%SZ)] $*" | tee -a "$HR_LOG"; }
. "$ROOT/scripts/release-diff.sh"

call() {
  if command -v nc >/dev/null 2>&1; then
    printf '%s\n' "$2" | timeout "${CALL_T:-120}" nc -U -N "$1" 2>/dev/null || true
  else
    printf '%s\n' "$2" | timeout "${CALL_T:-120}" socat - "UNIX-CONNECT:$1" 2>/dev/null || true
  fi
}

# struct keys NEW defines for the changed modules, as JSON {"Elixir.Mod": ["key", ...]}; null when unknown
new_structs() {
  local out list
  list=$(printf '"%s",' "$@"); list="[${list%,}]"
  out=$("$NEW/bin/polianka" eval "IO.puts(JSON.encode!(Map.new(for m <- $list, mod = String.to_atom(m), Code.ensure_loaded?(mod), function_exported?(mod, :__struct__, 0), do: {m, mod.__struct__() |> Map.from_struct() |> Map.keys() |> Enum.sort()})))" 2>/dev/null | tail -1) || true
  case "$out" in \{*) echo "$out" ;; *) echo null ;; esac
}

# mark a node pending for NEW (args: topic dir, id, the release it runs, the reasons) and start its follower
pending() {
  local dir=$1 id=$2 old=$3 why=$4 since
  if [ $check = 1 ]; then log "node $id: check only: $why: it would follow $NEW when idle or after the live-session grace"; return 0; fi
  since=$(jq -r --arg to "$NEW" 'select(.to == $to) | .since // empty' "$dir/follow.json" 2>/dev/null || true)
  since=${since:-$(date -u +%FT%TZ)}
  jq -n --arg from "$old" --arg to "$NEW" --arg why "$why" --arg s "$since" --arg t "$(date -u +%FT%TZ)" \
    '{from: $from, to: $to, reasons: $why, state: "pending", reason: "waiting for the node to be idle or its live turns to pass the grace", since: $s, updated: $t}' \
    > "$dir/follow.json"
  log "node $id: $why: not loaded, it follows $NEW when idle or after the live-session grace (scripts/node-follow.sh)"
  echo "[hot-reload $(date -u +%H:%M:%SZ)] $why: not loaded, pending on $NEW (since $since)" >> "$dir/node.log"
  if [ "${POLIANKA_FOLLOW_SPAWN:-1}" = 1 ]; then
    POLIANKA_TOPICS_DIR="$TOPICS" HOT_RELOAD_LOG="$HR_LOG" setsid nohup "$ROOT/scripts/node-follow.sh" "$id" \
      >/dev/null 2>>"$HR_LOG" </dev/null &
  fi
}

new_ebin="$NEW/lib/$(pe_app_dir "$NEW")/ebin"
apply=true; [ $check = 1 ] && apply=false
n=0
for dir in "$TOPICS"/*/; do
  dir=${dir%/} id=$(basename "$dir") sock="$dir/cli.sock"
  [ -S "$sock" ] || continue
  call "$sock" '{"verb":"ping"}' | grep -q '"pong":true' || continue
  n=$((n + 1))
  old=$(cat "$dir/release" 2>/dev/null || true)
  if [ -z "$old" ] || [ ! -d "$old" ]; then log "node $id: its release is unknown ($old): not loaded"; continue; fi
  old=$(readlink -f "$old")
  if [ "$old" = "$NEW" ]; then log "node $id: runs $NEW already"; continue; fi
  mapfile -t why < <(pe_restart_reasons "$old" "$NEW")
  if [ ${#why[@]} -gt 0 ]; then pending "$dir" "$id" "$old" "needs a restart (${why[*]})"; continue; fi
  mapfile -t mods < <(pe_changed_mods "$old" "$NEW")
  mods_json=$(printf '%s\n' "${mods[@]}" | jq -R 'select(length > 0)' | jq -sc .)
  structs=null; [ ${#mods[@]} -gt 0 ] && structs=$(new_structs "${mods[@]}")
  req=$(jq -cn --arg s "$ROOT/scripts/hot_load.exs" --arg e "$new_ebin" --argjson m "$mods_json" --argjson a $apply \
    --argjson ns "$structs" --arg r "$NEW" '{verb: "hot_load", script: $s, new_ebin: $e, mods: $m, apply: $a, new_structs: $ns, release: $r}')
  reply=$(call "$sock" "$req")
  result=$(jq -r '.result // empty' <<< "$reply" 2>/dev/null || true)
  case "$result" in
    "{:ok, "*)
      if [ $check = 1 ]; then log "node $id: check only: ${#mods[@]} module(s) would load live"
      else log "node $id: loaded live (${#mods[@]} module(s)), pinned: $(jq -r .pinned <<< "$reply")"; fi ;;
    "{:restart, "*) pending "$dir" "$id" "$old" "needs a restart (${result:0:160})" ;;
    *)
      err=$(jq -r '.error // empty' <<< "$reply" 2>/dev/null || true)
      case "$err" in
        *"unknown verb"*) pending "$dir" "$id" "$old" "its release has no hot_load verb yet" ;;
        *"needs a restart"*) pending "$dir" "$id" "$old" "${err:0:200}" ;;
        *) pending "$dir" "$id" "$old" "hot load failed: ${err:-no answer: ${reply:0:120}}" ;;
      esac ;;
  esac
done
log "topic nodes: $n answering"
