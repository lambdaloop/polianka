#!/usr/bin/env bash
# Hot load for topic nodes: every topic node that answers on its cli.sock gets the modules of release NEW that differ
# from the release it runs (topics/<id>/release, which a load rewrites), through the node's `hot_load` verb: the hub's
# own scripts/hot_load.exs runs inside the node, with the same refusals (supervisors, a changed @vsn, old code running).
# A node that needs a restart (dependencies, runtime config, ERTS, or a refused module) is only logged and keeps running:
# its sessions belong to a user's pjcode, so it is never restarted from here and starts on NEW next time.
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
  if [ ${#why[@]} -gt 0 ]; then log "node $id: needs a restart (${why[*]}): not loaded, it starts on the new release next time"; continue; fi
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
    "{:restart, "*) log "node $id: needs a restart: $result: not loaded, it starts on the new release next time" ;;
    *)
      err=$(jq -r '.error // empty' <<< "$reply" 2>/dev/null || true)
      case "$err" in
        *"unknown verb"*) log "node $id: its release has no hot_load verb yet: restart it once (bin/polianka-node stop, then pjcode)" ;;
        *) log "node $id: hot load failed: ${err:-no answer: $reply}" ;;
      esac ;;
  esac
done
log "topic nodes: $n answering"
