#!/usr/bin/env bash
# Move the hub data dir (core.db, search.db, edge.db, blobs, edge/, cookie, secrets) from
# NFS to local disk, or back. Backups, per-minute segments and the export view stay on NFS
# (POLIANKA_BACKUP_DIR / POLIANKA_EXPORT keep pointing there).
#
#   scripts/data-move.sh                 dry run: show what would happen
#   scripts/data-move.sh --live          move to local disk
#   scripts/data-move.sh --back          dry run of the way back
#   scripts/data-move.sh --back --live   copy the local data back to the NFS dir, point the unit there
#
# The databases are only copied as files while the node is stopped: nothing opens them
# (policy: never open the live core.db with sqlite). Blob files never change once written,
# so they are pre-copied while the hub runs and only the newest are copied in the outage.
# If the hub does not come up healthy on the new dir, the script points it back and restarts.
#
# Env overrides (tests): SYSTEMCTL, UNIT_DIR, NEW_DATA, OLD_DATA, HEALTH_URL, HEALTH_TRIES.
set -euo pipefail

unit=polianka-elixir
SYSTEMCTL=${SYSTEMCTL:-systemctl}
UNIT_DIR=${UNIT_DIR:-$HOME/.config/systemd/user/$unit.service.d}
dropin="$UNIT_DIR/data.conf"
NEW_DATA=${NEW_DATA:-/nvme1/karashchukl/polianka-data}
excl=(--exclude=/backups --exclude=/export --exclude=/segments --exclude='*.tmp-*')

live=0; back=0
for a in "$@"; do
  case "$a" in
    --live) live=1 ;;
    --back) back=1 ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done

say() { echo "[data-move $(date +%H:%M:%S)] $*"; }
run() { if [ $live = 1 ]; then "$@"; else echo "  would run: $*"; fi; }

unit_env() {
  $SYSTEMCTL --user show "$unit" -p Environment --value | tr ' ' '\n' | sed -n "s/^$1=//p" | tail -1
}

health_url() { local p; p=$(unit_env POLIANKA_PORT); echo "${HEALTH_URL:-http://127.0.0.1:${p:-8452}/health}"; }

healthy() {
  local url i out; url=$(health_url)
  for i in $(seq 1 "${HEALTH_TRIES:-120}"); do
    if out=$(curl -fsS --max-time 3 "$url" 2>/dev/null) && grep -q '"ok":true' <<<"$out"; then
      say "healthy: $url"; return 0
    fi
    sleep 1
  done
  say "NOT healthy after ${HEALTH_TRIES:-120} s: $url"; return 1
}

stop_node() {
  run $SYSTEMCTL --user stop "$unit"
  if [ $live = 1 ]; then
    local i
    for i in $(seq 1 60); do
      [ "$($SYSTEMCTL --user is-active "$unit" 2>/dev/null || true)" != active ] && return 0
      sleep 1
    done
    say "unit still active after 60 s"; return 1
  fi
}

start_node() { run $SYSTEMCTL --user daemon-reload; run $SYSTEMCTL --user start "$unit"; }

# byte-compare every database file the copy produced
verify() {
  local from=$1 to=$2 f n=0
  for f in "$from"/*.db "$from"/*.db-wal "$from"/*.db-shm "$from"/edge/*.db; do
    [ -e "$f" ] || continue
    cmp -s "$f" "$to/${f#"$from"/}" || { say "MISMATCH: $f"; return 1; }
    n=$((n + 1))
  done
  say "verified $n database files byte for byte"
}

cur=$(unit_env POLIANKA_DATA)
if [ $back = 0 ]; then
  OLD_DATA=${OLD_DATA:-$cur}
  from=$OLD_DATA; to=$NEW_DATA
  [ "$cur" = "$NEW_DATA" ] && { say "the unit already uses $NEW_DATA"; exit 0; }
else
  OLD_DATA=${OLD_DATA:-$(sed -n 's/^# moved from: //p' "$dropin" 2>/dev/null | tail -1)}
  [ -n "$OLD_DATA" ] || { say "no '# moved from:' line in $dropin: nothing to move back to"; exit 2; }
  from=$NEW_DATA; to=$OLD_DATA
fi

say "unit data dir now: ${cur:-?}"
say "copy: $from  ->  $to  (backups, segments, export stay where they are)"
[ -f "$from/core.db" ] || { say "no core.db in $from"; exit 2; }

size=$(du -sk --exclude=backups --exclude=export --exclude=segments "$from" | cut -f1)
free=$(df -Pk "$(dirname "$to")" | awk 'NR==2{print $4}')
say "data $((size / 1024)) MB, free at destination $((free / 1024)) MB"
[ "$free" -gt $((size * 2)) ] || { say "not enough free space (want 2x the data)"; exit 2; }

if [ $back = 0 ] && [ -e "$to" ] && [ -n "$(ls -A "$to" 2>/dev/null | grep -v '^blobs$' || true)" ]; then
  say "$to exists and holds more than blobs: refusing (move it aside first)"; exit 2
fi

# jcode daemons whose home lives in the data dir keep their old path until relaunched
nd=$(grep -lsz "JCODE_HOME=$from/" /proc/[0-9]*/environ 2>/dev/null | wc -l || true)
say "jcode daemons with a home under the data dir: $nd (they keep running on the old path)"

# 1. while the hub runs: blobs only (immutable files), no databases
say "pre-copy blobs while the hub runs"
run mkdir -p "$to"
run rsync -a --exclude='*.tmp-*' "$from/blobs/" "$to/blobs/"

# 2. outage
t0=$(date +%s)
say "OUTAGE starts: stopping $unit"
stop_node
say "copy everything but backups/segments/export (databases are closed now)"
run rsync -a --delete-delay "${excl[@]}" "$from/" "$to/"
[ $live = 1 ] && verify "$from" "$to"

if [ $back = 0 ]; then
  say "point the unit at $to (drop-in $dropin; cutover.conf keeps backups/export on NFS)"
  if [ $live = 1 ]; then
    mkdir -p "$UNIT_DIR"
    printf '%s\n' "# written by scripts/data-move.sh $(date -u +%FT%TZ)" "# moved from: $from" \
      "[Service]" "Environment=\"POLIANKA_DATA=$to\"" > "$dropin.new"
    mv "$dropin.new" "$dropin"
    echo "moved to $to at $(date -u +%FT%TZ); this copy is stale, rollback: scripts/data-move.sh --back --live" > "$from/MOVED.txt"
  else
    echo "  would write $dropin: POLIANKA_DATA=$to (# moved from: $from)"
  fi
else
  say "remove $dropin: the unit goes back to $to"
  run rm -f "$dropin"
  run rm -f "$to/MOVED.txt"
fi

start_node
if [ $live = 0 ]; then say "dry run done"; exit 0; fi
if healthy; then
  say "OUTAGE over: $(( $(date +%s) - t0 )) s from stop to healthy"
  exit 0
fi

# 3. not healthy: go back to the copy we came from (untouched by the failed boot)
say "ROLLBACK: new dir did not come up healthy"
stop_node
if [ $back = 0 ]; then rm -f "$dropin" "$from/MOVED.txt"; else
  printf '%s\n' "# restored by scripts/data-move.sh rollback" "# moved from: $to" "[Service]" \
    "Environment=\"POLIANKA_DATA=$from\"" > "$dropin"
fi
start_node
healthy && say "rolled back to $(unit_env POLIANKA_DATA); outage $(( $(date +%s) - t0 )) s"
exit 1
