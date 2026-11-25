#!/usr/bin/env bash
# Started detached (setsid) by hot-reload.sh when a hot load has to fall back to a restart. It survives the node
# stopping, restarts the unit (scripts/restart.sh: health check, rollback to the previous release), writes the final
# healthy/failed line to the hot-reload log and the outcome to the result file:
#   {"state":"done","ok":true|false,"ms":N,"line":"..."}   (+ <result>.out = restart.sh output)
# Usage: restart-finish.sh HOT_RELOAD_LOG RESULT_FILE
set -u
HR_LOG=$1
RES=$2
ROOT=$(cd "$(dirname "$0")/.." && pwd)
log() { echo "[hot-reload $(date -u +%H:%M:%SZ)] $*" >> "$HR_LOG"; }
t0=$(date +%s%3N)
args=()
if [ -n "${PE_RESTART_REF:-}" ]; then args=("$PE_RESTART_REF"); fi   # the commit the hot reload was for, not the main tip
out=$("${RESTART_CMD:-$ROOT/scripts/restart.sh}" ${args[@]+"${args[@]}"} 2>&1)
rc=$?
printf '%s\n' "$out" | sed 's/^/[restart] /' >> "$HR_LOG"
ms=$(( $(date +%s%3N) - t0 ))
if [ $rc = 0 ]; then
  ok=true; line="restarted on the new release, healthy"
  log "healthy (after restart, $((ms / 1000))s)"
else
  ok=false; line="restart failed (restart.sh exit $rc; a bad release is rolled back to the previous one)"
  log "FAILED: restart.sh exit $rc after $((ms / 1000))s"
fi
printf '%s\n' "$out" > "$RES.out"
printf '{"state":"done","ok":%s,"ms":%d,"line":"%s","at":"%s"}\n' "$ok" "$ms" "$line" "$(date -u +%FT%TZ)" > "$RES.tmp" && mv -f "$RES.tmp" "$RES"
