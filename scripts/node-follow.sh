#!/usr/bin/env bash
# Moves a topic node onto the hub release when a hot reload could not load it in place. scripts/node-hot-load.sh marks
# the node pending in topics/<id>/follow.json (`to`). While the node answers, this waits until it has a holder attached,
# then stops it once it is idle, or once a live session has had GRACE seconds to finish its turn (its sessions are detached
# daemons and keep running), starts `to` through
# bin/polianka-node, attaches the old holders again and checks the new node: its process runs `to` and it is not
# closing. A start that fails, or a node on the wrong release, is rolled back once to the release the node ran before,
# and this stops (the next reload writes the target again). A node that does not answer is never started here: it stays
# down, and its next open starts var/releases/current, which is the target. Every step goes to topics/<id>/node.log and
# var/hot-reload.log; the state is in topics/<id>/follow.json.
# Usage: scripts/node-follow.sh TOPIC_ID
# Environment: POLIANKA_TOPICS_DIR, HOT_RELOAD_LOG, POLIANKA_FOLLOW_POLL (s, default 10), POLIANKA_FOLLOW_ONCE=1 (one
# decision, then exit: tests), POLIANKA_FOLLOW_STOP_WAIT (s, default 60), POLIANKA_FOLLOW_BOOT_WAIT (s, default 90),
# POLIANKA_FOLLOW_LAUNCHER (default bin/polianka-node), CALL_T (s per request, default 20), POLIANKA_FOLLOW_GRACE (s a live
# session may run before a mid-turn restart, default 20), POLIANKA_FOLLOW_GRACE_POLL (s between checks in the grace, default 2).
# Exit: 0 done or nothing to do (or the node is down), 1 the swap failed (rolled back or left down).
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
id=${1:?usage: scripts/node-follow.sh TOPIC_ID}
TOPICS=${POLIANKA_TOPICS_DIR:-/nvme1/${USER:-$(id -un)}/polianka-data/topics}
HR_LOG=${HOT_RELOAD_LOG:-$ROOT/var/hot-reload.log}
DIR=$TOPICS/$id SOCK=$TOPICS/$id/cli.sock FOLLOW=$TOPICS/$id/follow.json MARK=$TOPICS/$id/release
POLL=${POLIANKA_FOLLOW_POLL:-10} STOP_WAIT=${POLIANKA_FOLLOW_STOP_WAIT:-60} BOOT_WAIT=${POLIANKA_FOLLOW_BOOT_WAIT:-90}
LAUNCHER=${POLIANKA_FOLLOW_LAUNCHER:-$ROOT/bin/polianka-node}
GRACE=${POLIANKA_FOLLOW_GRACE:-20} GRACE_POLL=${POLIANKA_FOLLOW_GRACE_POLL:-2} BUSY_SINCE="" SLEEP_FOR=""
RETRIES=${POLIANKA_FOLLOW_RETRIES:-5} RETRY_WAIT=${POLIANKA_FOLLOW_RETRY_WAIT:-60}

# one follower per topic: a second one exits at once (the running one reads the target again on every round)
[ -d "$DIR" ] || exit 1
exec 8>>"$DIR/follow.lock" || exit 1
flock -n 8 || { echo "[node-follow $(date -u +%H:%M:%SZ)] node $id: another follower holds follow.lock: it reads the target again each round" >>"$DIR/node.log"; exit 0; }

log() {
  local line="[node-follow $(date -u +%H:%M:%SZ)] node $id: $*"
  echo "$line" >>"$DIR/node.log"
  echo "$line" >>"$HR_LOG"
}

call() { # one JSON request on the node's cli.sock, its one reply line on stdout
  if command -v nc >/dev/null 2>&1; then
    printf '%s\n' "$1" | timeout "${CALL_T:-20}" nc -U -N "$SOCK" 2>/dev/null || true
  else
    printf '%s\n' "$1" | timeout "${CALL_T:-20}" socat - "UNIX-CONNECT:$SOCK" 2>/dev/null || true
  fi
}

answers() { [ -S "$SOCK" ] && [ "$(call '{"verb":"ping"}' | jq -r '.pong // false' 2>/dev/null)" = true ]; }

# a process that still exists and is not a zombie (a stopped node whose parent has not reaped it yet)
pid_alive() { [ -n "$1" ] && [ -d "/proc/$1" ] && [ "$(awk '/^State:/ {print $2}' "/proc/$1/status" 2>/dev/null)" != Z ]; }

# the release directory a node's beam runs from: <rel>/erts-N/bin/beam.smp, three levels up (empty when not a release)
running_release() {
  local exe
  [ -n "$1" ] || return 0
  exe=$(readlink -f "/proc/$1/exe" 2>/dev/null) || return 0
  case "$exe" in
    */erts-*/bin/beam*) dirname "$(dirname "$(dirname "$exe")")" ;;
  esac
  return 0
}

commit_of() { cut -c1-8 "$1/.commit" 2>/dev/null; }
target() { jq -r '.to // empty' "$FOLLOW" 2>/dev/null || true; }

# the state and reason in the follow file, for the hub's health and the node log
set_state() {
  [ -f "$FOLLOW" ] || return 0
  jq --arg s "$1" --arg r "$2" --arg t "$(date -u +%FT%TZ)" '.state = $s | .reason = $r | .updated = $t' "$FOLLOW" \
    >"$FOLLOW.tmp" && mv -f "$FOLLOW.tmp" "$FOLLOW"
}

write_marker() { printf '%s' "$1" >"$MARK.tmp" && mv -f "$MARK.tmp" "$MARK"; }

# the follow file goes once it still names the target this follower finished (a newer reload may have rewritten it)
finish_follow() {
  [ "$(target)" = "$1" ] && rm -f "$FOLLOW"
  return 0
}

# attach each holder of the stopped node whose process still lives (arg: the node's status JSON); prints how many
reattach() {
  local pid kind r n=0
  while IFS=$'\t' read -r pid kind; do
    pid_alive "$pid" || continue
    r=$(call "$(jq -cn --arg p "$pid" --arg k "$kind" '{verb: "attach", pid: $p, kind: $k}')")
    if jq -e '.ok == true' >/dev/null 2>&1 <<< "$r"; then n=$((n + 1)); fi
  done < <(jq -r '(.holders // {}) | to_entries[] | "\(.key)\t\(.value.kind // "tui")"' <<< "$1" 2>/dev/null)
  echo "$n"
}

# stop the node (arg: its process id) and wait until its process is gone and it stops answering
stop_node() {
  local pid=$1 i
  call '{"verb":"stop"}' >/dev/null
  for ((i = 0; i < STOP_WAIT * 2; i++)); do
    if ! answers && ! pid_alive "$pid"; then return 0; fi
    sleep 0.5
  done
  return 1
}

# start a release's node through the launcher (arg: release dir); the lock fds of this follower are not passed on
launch() {
  POLIANKA_RELEASE="$1/bin/polianka" POLIANKA_NODE_WAIT="$BOOT_WAIT" POLIANKA_TOPICS_DIR="$TOPICS" \
    "$LAUNCHER" start "$id" 6>&- 7>&- 8>&- >>"$DIR/node.log" 2>&1
}

# back to the release the node ran before (args: from, why, the status JSON it had), once
rollback() {
  local from=$1 why=$2 held=$3 n
  log "start failed ($why): rolling back to ${from:-no known release}"
  set_state rolled_back "start failed ($why)"
  if [ -n "$from" ] && launch "$from" && answers; then
    n=$(reattach "$held")
    log "rolled back: node on $from, $n holder(s) re-attached"
    set_state rolled_back "start failed ($why): back on $from"
  else
    log "rollback to ${from:-no known release} failed: node is down, not started again"
    set_state node_down "start failed ($why); rollback failed: its next open starts the target"
  fi
  return 1
}

# stop the node, start `to`, attach its holders again, check it (args: to, from, the status JSON, how it was reached)
restart() {
  local to=$1 from=$2 held=$3 how=$4 n vst cur
  # shared locks on both releases while the swap runs: the release sweep keeps a locked release
  if touch "$to/.in-use" 2>/dev/null; then exec 7>>"$to/.in-use"; flock -s -w 5 7 || true; fi
  if [ -n "$from" ] && touch "$from/.in-use" 2>/dev/null; then exec 6>>"$from/.in-use"; flock -s -w 5 6 || true; fi
  log "$how: stopping the node on ${from:-an unknown release} to start $to ($(commit_of "$to")), $(jq '(.holders // {}) | length' <<< "$held") holder(s)"
  set_state restarting "stopping the node on ${from:-an unknown release} to start $to"
  if ! stop_node "$(jq -r '.os_pid // empty' <<< "$held")"; then
    log "stop did not take within ${STOP_WAIT}s: still on ${from:-its release}; not restarted"
    set_state stop_failed "stop did not take within ${STOP_WAIT}s"
    return 1
  fi
  if ! launch "$to" || ! answers; then rollback "$from" "node did not come up on $to" "$held"; return 1; fi
  n=$(reattach "$held")
  vst=$(call '{"verb":"status"}')
  cur=$(running_release "$(jq -r '.os_pid // empty' <<< "$vst")")
  if [ "$cur" != "$to" ] || [ "$(jq -r '.closing // false' <<< "$vst")" = true ]; then
    rollback "$from" "node runs ${cur:-an unknown release}, not $to" "$held"
    return 1
  fi
  write_marker "$to"
  finish_follow "$to"
  log "node now on $to ($(commit_of "$to")), $n holder(s) re-attached: done"
  return 0
}

# keep a pending reason in follow.json and the log (logged only when it changes)
pending_reason() {
  [ "$(jq -r '.reason // empty' "$FOLLOW" 2>/dev/null)" = "$1" ] || log "$1"
  set_state pending "$1"
}

# one decision: 0 finished or nothing to do, 1 failed, 4 wait and poll again (SLEEP_FOR s), 5 restarted: decide again
decide() {
  local to st cur live holders elapsed
  SLEEP_FOR=$POLL
  to=$(target)
  [ -n "$to" ] || return 0
  to=$(readlink -f "$to" 2>/dev/null || echo "$to")
  if ! answers; then
    set_state node_down "node not running: not started; its next open starts $to"
    log "node is down: not started (its next open starts $to)"
    return 0
  fi
  st=$(call '{"verb":"status"}')
  cur=$(running_release "$(jq -r '.os_pid // empty' <<< "$st")")
  if [ "$cur" = "$to" ]; then
    write_marker "$to"
    finish_follow "$to"
    log "node already runs $to: done"
    return 0
  fi
  live=$(jq -r '.live // 0' <<< "$st")
  holders=$(jq -r '(.holders // {}) | length' <<< "$st")
  if [ "${holders:-0}" -eq 0 ]; then
    BUSY_SINCE=""
    pending_reason "waiting: no holder attached; restarts on $to when one attaches (node runs ${cur:-an unknown release})"
    return 4
  fi
  if [ "${live:-0}" -eq 0 ]; then
    BUSY_SINCE=""
    if restart "$to" "${cur:-$(cat "$MARK" 2>/dev/null || true)}" "$st" "idle"; then return 5; fi
    return 1
  fi
  [ -n "$BUSY_SINCE" ] || BUSY_SINCE=$(date +%s)
  elapsed=$(( $(date +%s) - BUSY_SINCE ))
  if [ "$elapsed" -lt "$GRACE" ]; then
    SLEEP_FOR=$GRACE_POLL
    pending_reason "waiting up to ${GRACE}s for $live live session(s) to finish, then restarts mid-turn on $to (node runs ${cur:-an unknown release})"
    return 4
  fi
  if restart "$to" "${cur:-$(cat "$MARK" 2>/dev/null || true)}" "$st" "mid-turn: $live live session(s) after ${elapsed}s grace"; then return 5; fi
  return 1
}

# a failed restart is tried again: RETRIES attempts in all, RETRY_WAIT s more after each failed one, then it gives up
# (the reason stays in follow.json and /health until the next hot reload). A node that is down is not retried here.
main() {
  local rc tries=0 why
  while :; do
    decide
    rc=$?
    case $rc in
      4) [ -n "${POLIANKA_FOLLOW_ONCE:-}" ] && exit 0; sleep "$SLEEP_FOR" ;;
      5) tries=0 ;;
      1)
        tries=$((tries + 1))
        why=$(jq -r '.reason // empty' "$FOLLOW" 2>/dev/null || true)
        if ! answers; then exit 1; fi
        if [ "$tries" -ge "$RETRIES" ]; then
          set_state "$(jq -r '.state // "failed"' "$FOLLOW" 2>/dev/null || echo failed)" "$why; gave up after $tries attempt(s)"
          log "gave up after $tries attempt(s): $why"
          exit 1
        fi
        set_state retrying "$why; attempt $tries of $RETRIES failed, trying again in $((RETRY_WAIT * tries)) s"
        log "attempt $tries of $RETRIES failed ($why): trying again in $((RETRY_WAIT * tries)) s"
        sleep $((RETRY_WAIT * tries))
        ;;
      *) exit "$rc" ;;
    esac
  done
}
main
