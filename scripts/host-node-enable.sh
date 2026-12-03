#!/usr/bin/env bash
# Switch the on-demand host node (docs/host-node.md) on or off for the live polianka node.
# Usage: scripts/host-node-enable.sh [check | enable [--yes] | rollback]
#   check     (default) read-only. Prints the state of the drop-in, env file and host node, the open topics and the
#             jcode processes that enable would close or wait for. Exit 1 when enable would refuse: no host token,
#             or the script runs inside a jcode session.
#   enable    closes the running jcode sessions itself, then proceeds:
#             1. refuses inside a jcode session (the topic that runs the script would close under it) and when the
#                live node is not healthy; lists the open topics (folder, sessions) and the jcode processes;
#             2. needs --yes, or a typed "close" on stdin; nothing is closed without it;
#             3. runs `bin/polianka topic close <topic id>` from each topic's folder. The hub stops the sessions, so
#                the live node does not relaunch them. Never pkill.
#             4. waits up to 60 s for this user's jcode processes to exit. Survivors are listed and enable stops
#                with exit 1. Nothing is killed.
#             5. writes the drop-in $UNIT_DIR/polianka-elixir.service.d/host-node.conf (Environment=POLIANKA_REMOTE_EDGES=1;
#                a different file there is backed up first), writes ~/.config/polianka/host-node.env, runs
#                bin/polianka-host ensure, systemctl --user daemon-reload, restarts the live node with
#                scripts/restart.sh (deploys main first when main differs from the running release), checks health
#                before and after, then waits up to 60 s for the core to see this machine's edge (<hostname -s>-host).
#   rollback  removes the env file and the drop-in this script wrote, stops the host node, daemon-reload,
#             restarts the live node and checks health. Other drop-ins (cutover.conf, data.conf) are not touched.
#             It closes nothing.
# Run enable from your own shell, not from inside a jcode session: closing the topic that runs the script ends
# the script too, so enable refuses when a parent process is a jcode.
# Exit: 0 done, 1 refused or failed, 2 usage. Test seams (throwaway core only, never set them for the live node):
#   POLIANKA_HOST_JCODE_MATCH  regex for jcode processes, matched on name, argv0 and args (default ^jcode|/jcode-supervisor/)
#   POLIANKA_HOST_UNIT_DIR     the systemd user unit dir (default ~/.config/systemd/user)
#   POLIANKA_HOST_WAIT_SECS    how long enable waits for the jcode processes to exit (default 60)
#   POLIANKA_PRESENCE_DIR      where bin/polianka keeps the TUI presence files (default ${XDG_STATE_HOME:-~/.local/state}/polianka/attached)
#   POLIANKA_PRESENCE_TTL      a presence file older than this many seconds counts as gone (default 20, as bin/polianka-leave)
#   POLIANKA_HOST_SETTLE_SECS  how long enable waits after the close before it checks that no topic came back (default 15)
#   POLIANKA_HOST_CLI          bin/polianka used for topic close (default $ROOT/bin/polianka)
#   POLIANKA_HOST_BIN          bin/polianka-host used for ensure and stop (default $ROOT/bin/polianka-host)
#   POLIANKA_RELEASE           release whose rpc reads the topics and the edge (default $ROOT/var/releases/current/bin/polianka)
#   POLIANKA_HOST_RESTART      restart command (default scripts/restart.sh)
#   POLIANKA_HOST_SYSTEMCTL    command for daemon-reload (default: systemctl --user)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UNIT=polianka-elixir
UNIT_DIR="${POLIANKA_HOST_UNIT_DIR:-$HOME/.config/systemd/user}"
DROPIN_DIR="$UNIT_DIR/$UNIT.service.d"
DROPIN="$DROPIN_DIR/host-node.conf"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/polianka"
ENV_FILE="$CONF_DIR/host-node.env"
TOKEN_FILE="$CONF_DIR/host-node.token"
HOST="${POLIANKA_HOST_BIN:-$ROOT/bin/polianka-host}"
CLI="${POLIANKA_HOST_CLI:-$ROOT/bin/polianka}"
REL="${POLIANKA_RELEASE:-$ROOT/var/releases/current/bin/polianka}"
RESTART="${POLIANKA_HOST_RESTART:-$ROOT/scripts/restart.sh}"
JCODE_MATCH="${POLIANKA_HOST_JCODE_MATCH:-^jcode|/jcode-supervisor/}"
QUIET_WAIT="${POLIANKA_HOST_WAIT_SECS:-60}"
PRESENCE_DIR="${POLIANKA_PRESENCE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/polianka/attached}"
PRESENCE_TTL="${POLIANKA_PRESENCE_TTL:-20}"
SETTLE_SECS="${POLIANKA_HOST_SETTLE_SECS:-15}"
ASSUME_YES=0

say() { printf '%s\n' "$*"; }
die() { printf 'host-node-enable: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
usage: scripts/host-node-enable.sh [check | enable [--yes] | rollback]
  check     read-only: prints the state, the open topics and the jcode processes enable would close or wait for (default)
  enable    closes the open topics (asks for --yes or a typed close first), waits for the jcode processes to exit,
            writes the host node drop-in and env file, runs bin/polianka-host ensure, daemon-reload, restarts the live node, health before/after
  rollback  removes the env file and the drop-in, stops the host node, daemon-reload, restarts the live node, health before/after
EOF
}

# unit_env KEY: the value of the last Environment=KEY=... line in the live user unit and its drop-ins
unit_env() {
  local files=() f
  [ -f "$UNIT_DIR/$UNIT.service" ] && files+=("$UNIT_DIR/$UNIT.service")
  for f in "$UNIT_DIR/$UNIT.service.d/"*.conf; do
    [ -f "$f" ] && files+=("$f")
  done
  [ ${#files[@]} -gt 0 ] || return 0
  sed -n "s/^Environment=\"\{0,1\}$1=//p" "${files[@]}" | tail -1 | tr -d '"'
}

live_port() {
  local p
  p="$(unit_env POLIANKA_PORT)"
  echo "${p:-8452}"
}

# health LABEL: one health line for the live node; 1 when it is not ok
health() {
  local url="http://127.0.0.1:$(live_port)/health" out
  if out="$(curl -fsS --max-time 3 "$url" 2>/dev/null)" && grep -q '"ok":true' <<<"$out"; then
    say "health $1: ok $url ${out:0:120}"
    return 0
  fi
  say "health $1: NOT ok $url"
  return 1
}

# jcode_procs: this user's jcode processes (name or argv0 matches JCODE_MATCH, or a jcode-supervisor beam)
jcode_procs() {
  local pid comm args arg0
  ps -u "$(id -u)" -o pid=,comm=,args= | while read -r pid comm args; do
    [ "$pid" = "$$" ] && continue
    arg0="${args%% *}"
    arg0="${arg0##*/}"
    if [[ $comm =~ $JCODE_MATCH || $arg0 =~ $JCODE_MATCH || $args =~ $JCODE_MATCH ]]; then
      printf '%s %s %s\n' "$pid" "$comm" "${args:0:100}"
    fi
  done
}

# jcode_ancestor: the first process above this script that matches JCODE_MATCH (a jcode session's shell); 1 when none
jcode_ancestor() {
  local pid=$PPID line ppid comm args arg0
  while [ "${pid:-0}" -gt 1 ]; do
    line="$(ps -o ppid=,comm=,args= -p "$pid" 2>/dev/null || true)"
    [ -n "$line" ] || return 1
    read -r ppid comm args <<<"$line"
    arg0="${args%% *}"
    arg0="${arg0##*/}"
    if [[ $comm =~ $JCODE_MATCH || $arg0 =~ $JCODE_MATCH || $args =~ $JCODE_MATCH ]]; then
      printf '%s %s %s\n' "$pid" "$comm" "${args:0:100}"
      return 0
    fi
    pid="$ppid"
  done
  return 1
}

# core_rpc EXPR: evaluates EXPR on the live node through the release's rpc, with the cookie of the unit's
# POLIANKA_DATA (as scripts/rehearsal/rpc.sh does); nonzero when the node or its cookie is missing
core_rpc() {
  local data
  data="$(unit_env POLIANKA_DATA)"
  data="${data:-$ROOT/var/data}"
  [ -s "$data/cookie" ] || return 1
  RELEASE_COOKIE="$(cat "$data/cookie")" timeout 20 "$REL" rpc "$1"
}

# TOPICS_EXPR: one line per open topic, "topic|<topic id>|<folder>|<slug or name>|<sessions>": a manager or root
# that is not finished, and the count of its unfinished sessions. Read only.
TOPICS_EXPR='live = Enum.reject(Map.values(Polianka.Edge.Runtime.sessions()), &(&1["status"] in ["complete", "killed", "dead", "released"])); for m <- live, m["role"] in ["manager", "root"], is_binary(m["topic"]), do: IO.puts(Enum.join(["topic", m["topic"], m["cwd"] || "", m["slug"] || m["name"] || m["topic"], Integer.to_string(Enum.count(live, &(&1["topic"] == m["topic"])))], "|"))'

# open_topics: the topic lines above; nonzero when the core cannot be asked
open_topics() {
  local out
  out="$(core_rpc "$TOPICS_EXPR")" || return 1
  grep '^topic|' <<<"$out" || true
}

count_topics() { awk -F'|' '$1 == "topic" && !seen[$2]++ { n++ } END { print n + 0 }' <<<"$1"; }
count_sessions() { awk -F'|' '$1 == "topic" && !seen[$2]++ { s += $5 } END { print s + 0 }' <<<"$1"; }

# topic_report TEXT: the open topics for the operator, one per line
topic_report() {
  awk -F'|' '$1 == "topic" && !seen[$2]++ { printf "      %s  folder %s  %s session(s)  (topic %s)\n", $4, $3, $5, $2 }' <<<"$1"
}

# tui_attached: one line per jcode TUI attached to a topic. bin/polianka writes a presence file per TUI (named host.pid,
# the pid is the launcher) and bin/polianka-leave keeps it fresh every 5 s; a file older than PRESENCE_TTL is gone.
tui_attached() {
  local f mt pid now
  now="$(date +%s)"
  for f in "$PRESENCE_DIR"/*/*; do
    [ -f "$f" ] || continue
    mt="$(stat -c %Y "$f" 2>/dev/null)" || continue
    [ $((now - mt)) -lt "$PRESENCE_TTL" ] || continue
    pid="${f##*.}"
    echo "pid $pid, folder $(readlink "/proc/$pid/cwd" 2>/dev/null || echo unknown)"
  done
}

# blockers: one line per reason enable must not run (empty when clear)
blockers() {
  local anc tui line
  if anc="$(jcode_ancestor)"; then
    echo "this script runs inside a jcode session ($anc): closing its topic would end it. Run it from your own shell."
  fi
  if [ ! -s "$TOKEN_FILE" ]; then
    echo "hub not ready: no host token at $TOKEN_FILE (save the paired token there, mode 0600; see docs/host-node.md)"
  fi
  tui="$(tui_attached)"
  while IFS= read -r line; do
    if [ -n "$line" ]; then echo "a jcode TUI is attached to a topic ($line): quit the TUI on that topic first, then run enable again"; fi
  done <<<"$tui"
}

# dropin_text: the drop-in this script owns (enable writes it, rollback removes it)
dropin_text() {
  cat <<'EOF'
# written by scripts/host-node-enable.sh enable (docs/host-node.md); rollback removes this file
[Service]
Environment=POLIANKA_REMOTE_EDGES=1
EOF
}

# dropin_state: missing | same | other, for the drop-in file this script owns
dropin_state() {
  if [ ! -e "$DROPIN" ]; then
    echo missing
  elif cmp -s "$DROPIN" <(dropin_text); then
    echo same
  else
    echo other
  fi
}

dropin_report() {
  case "$(dropin_state)" in
    missing) echo "absent ($DROPIN); enable writes it" ;;
    same) echo "present and matches ($DROPIN)" ;;
    other) echo "present but differs ($DROPIN); enable backs it up and writes the script's copy" ;;
  esac
}

# write_dropin: writes the drop-in unless it already has this content; a different file is backed up first
write_dropin() {
  local state backup tmp
  state="$(dropin_state)"
  case "$state" in
    same)
      say "drop-in already in place: $DROPIN"
      return 0
      ;;
    other)
      backup="$DROPIN.bak.$(date -u +%Y%m%dT%H%M%SZ)"
      cp -p "$DROPIN" "$backup"
      say "backed up a different $DROPIN to $backup"
      ;;
  esac
  mkdir -p "$DROPIN_DIR"
  tmp="$DROPIN.tmp.$$"
  dropin_text >"$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$DROPIN"
  say "wrote $DROPIN (Environment=POLIANKA_REMOTE_EDGES=1)"
}

# remove_dropin: removes the drop-in this script writes; a file with other content is moved aside, not deleted
remove_dropin() {
  local state backup
  state="$(dropin_state)"
  case "$state" in
    missing) say "drop-in already absent: $DROPIN" ;;
    same) rm -f "$DROPIN"; say "removed $DROPIN" ;;
    other)
      backup="$DROPIN.bak.$(date -u +%Y%m%dT%H%M%SZ)"
      mv -f "$DROPIN" "$backup"
      say "$DROPIN differs from the script's copy; moved it to $backup"
      ;;
  esac
}

# reload_units: systemctl --user daemon-reload, so the live unit picks up the drop-in change
reload_units() {
  if [ -n "${POLIANKA_HOST_SYSTEMCTL:-}" ]; then
    "$POLIANKA_HOST_SYSTEMCTL" daemon-reload
  else
    systemctl --user daemon-reload
  fi
}

# edge_state: the core's view of this machine's edge (name = <hostname -s>-host, the default in bin/polianka-host)
edge_state() {
  local name out
  name="$(hostname -s)-host"
  out="$(core_rpc "case Map.get(Polianka.EdgeLink.Core.edges(), \"$name\") do %{up: true} -> IO.puts(\"EDGE up\"); _ -> IO.puts(\"EDGE down\") end" 2>/dev/null | tail -n 1)" || true
  case "$out" in
    "EDGE up") echo up ;;
    "EDGE down") echo down ;;
    *) echo unknown ;;
  esac
}

# write_env_text: the env file for the host node, pointing at the live node's port
write_env_text() {
  cat <<EOF
# written by scripts/host-node-enable.sh enable (docs/host-node.md); rollback removes this file
POLIANKA_CORE_URL=ws://127.0.0.1:$(live_port)/ws/edge
POLIANKA_EDGE_TOKEN_FILE=$TOKEN_FILE
EOF
}

# close_topics TEXT: bin/polianka topic close for each open topic, run from the topic's own folder (the CLI finds the
# topic by its folder). A failed close is counted and the rest still run; the wait after it decides.
close_topics() {
  local tag topic cwd label n out failed=0
  while IFS='|' read -r tag topic cwd label n; do
    [ "$tag" = topic ] || continue
    if [ ! -d "$cwd" ]; then
      say "  cannot close $label ($topic): its folder $cwd is gone"
      failed=$((failed + 1))
    elif out="$(cd "$cwd" && "$CLI" topic close "$topic" </dev/null 2>&1)"; then
      say "  $label ($topic): $out"
    else
      say "  close failed for $label ($topic): $out"
      failed=$((failed + 1))
    fi
  done <<<"$1"
  if [ "$failed" -gt 0 ]; then say "  $failed topic(s) could not be closed"; fi
  return 0
}

# confirm_close: enable ends the sessions listed above; only --yes or a typed "close" lets it go on. The operator quits
# the TUI on each topic first: a TUI still attached re-attaches the topic within 5 s and relaunches its manager.
confirm_close() {
  local answer=""
  if [ "$ASSUME_YES" = 1 ]; then
    say "--yes given: closing without a prompt (you quit the TUI on each topic above first)"
    return 0
  fi
  if [ -t 0 ]; then printf 'Have you quit the jcode TUI on each topic above? Type close to end these sessions and enable the host node (anything else stops here): ' >&2; fi
  IFS= read -r answer || true
  [ "$answer" = close ] || die "not confirmed; nothing was closed (quit the TUI on each topic, then run enable --yes, or type close at the prompt)"
}

# wait_quiet: polls until no jcode process of this user is left, up to QUIET_WAIT seconds; 1 and a list when some remain
wait_quiet() {
  local deadline procs
  deadline=$((SECONDS + QUIET_WAIT))
  say "waiting up to ${QUIET_WAIT} s for the jcode processes to exit"
  while :; do
    procs="$(jcode_procs)"
    if [ -z "$procs" ]; then
      say "no jcode process left"
      return 0
    fi
    ((SECONDS < deadline)) || break
    sleep 2
  done
  say "still running after ${QUIET_WAIT} s (not killed; stop them, then run enable again):"
  sed 's/^/    /' <<<"$procs"
  return 1
}

# reopen_check LABEL: 0 when no topic is open and no TUI is attached; else says what is there and returns 1
reopen_check() {
  local text topics tui
  if ! text="$(open_topics)"; then
    say "  could not list the open topics ($1)"
    return 1
  fi
  topics="$(count_topics "$text")"
  if [ "$topics" -gt 0 ]; then
    say "  open topics ($1):"
    topic_report "$text"
    return 1
  fi
  tui="$(tui_attached)"
  if [ -n "$tui" ]; then
    say "  a jcode TUI is attached ($1):"
    sed 's/^/       /' <<<"$tui"
    return 1
  fi
  return 0
}

check() {
  local problems host_state text topics sessions procs tui
  say "host node check (read-only)"
  say "  live unit:       $UNIT_DIR/$UNIT.service (port $(live_port))"
  health "now" || true
  host_state="$("$HOST" status 2>/dev/null || true)"
  say "  host node:       ${host_state:-unknown}"
  say "  core edge:       $(edge_state) ($(hostname -s)-host, as the core sees it)"
  say "  drop-in:         $(dropin_report)"
  if [ -f "$ENV_FILE" ]; then
    say "  env file:        present ($ENV_FILE), keys: $(sed -n 's/^\(POLIANKA_[A-Z_]*\)=.*/\1/p' "$ENV_FILE" | tr '\n' ' ')"
  else
    say "  env file:        absent ($ENV_FILE)"
  fi
  problems="$(blockers)"
  if text="$(open_topics)"; then
    topics="$(count_topics "$text")"
    sessions="$(count_sessions "$text")"
    say "  open topics:     $topics ($sessions session(s)); enable closes them first"
    if [ "$topics" -gt 0 ]; then topic_report "$text"; fi
  else
    problems="${problems}${problems:+$'\n'}could not list the open topics from the core (release rpc failed)"
    say "  open topics:     unknown (core rpc failed)"
  fi
  tui="$(tui_attached)"
  if [ -n "$tui" ]; then
    say "  jcode TUI:       attached (quit it on its topic first; enable refuses):"
    sed 's/^/       /' <<<"$tui"
  else
    say "  jcode TUI:       none attached"
  fi
  procs="$(jcode_procs)"
  if [ -n "$procs" ]; then
    say "  jcode processes: $(wc -l <<<"$procs") running; enable waits up to ${QUIET_WAIT} s for them to exit after the close:"
    sed 's/^/       /' <<<"$procs"
  else
    say "  jcode processes: none"
  fi
  if [ -n "$problems" ]; then
    say "  blockers:"
    sed 's/^/    /' <<<"$problems"
    say "verdict: refused, enable will not run"
    return 1
  fi
  say "verdict: clear to enable"
  say "enable would:"
  say "  1. ask for --yes or a typed close, after you quit the TUI on each topic above (nothing is closed without it)"
  say "  2. run bin/polianka topic close <topic id> from each topic's folder (the hub stops the sessions; no pkill)"
  say "  3. wait up to ${QUIET_WAIT} s for the jcode processes to exit; survivors stop enable and are not killed"
  say "  4. settle ${SETTLE_SECS} s, then stop if a topic is open again or a TUI is attached (before any file is written)"
  say "  5. write $DROPIN (Environment=POLIANKA_REMOTE_EDGES=1); a different file there is backed up first; skipped when it already matches"
  say "  6. write $ENV_FILE (mode 600):"
  write_env_text | sed 's/^/       /'
  say "  7. run $HOST ensure (starts node polianka-host-$(id -u)@127.0.0.1)"
  say "  8. systemctl --user daemon-reload"
  say "  9. restart the live node: $RESTART (deploys main first when main differs from the running release)"
  say "  10. health check before and after, wait up to 60 s for the core to see the edge, then stop if a topic is open again"
}

# undo_enable: puts the env file and the drop-in back as they were before enable, and stops the host node
undo_enable() {
  if [ "$HAD_ENV" = 1 ]; then printf '%s\n' "$PREV_ENV" >"$ENV_FILE"; else rm -f "$ENV_FILE"; fi
  if [ "$HAD_DROPIN" = 1 ]; then printf '%s\n' "$PREV_DROPIN" >"$DROPIN"; else rm -f "$DROPIN"; fi
  "$HOST" stop >/dev/null 2>&1 || true
}

enable() {
  local problems text topics sessions procs deadline edge tmp a
  for a in "$@"; do
    case "$a" in
      --yes) ASSUME_YES=1 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  problems="$(blockers)"
  if [ -n "$problems" ]; then
    sed 's/^/  /' <<<"$problems" >&2
    die "enable refused (see above); nothing was changed"
  fi
  health before || die "live node is not healthy before enable; not touching it"
  text="$(open_topics)" || die "could not list the open topics from the core (release rpc failed); nothing was closed"
  topics="$(count_topics "$text")"
  sessions="$(count_sessions "$text")"
  procs="$(jcode_procs)"
  if [ "$topics" -gt 0 ] || [ -n "$procs" ]; then
    say "enable closes the running jcode sessions first. Closing a topic ends its sessions; they resume when the topic is opened again."
    say "Quit the jcode TUI on each topic listed below first (enable stops while one is attached), and do not open these topics until enable finishes."
    say "open topics: $topics ($sessions session(s))"
    if [ "$topics" -gt 0 ]; then topic_report "$text"; fi
    if [ -n "$procs" ]; then
      say "jcode processes now:"
      sed 's/^/       /' <<<"$procs"
    fi
    if [ "$topics" -gt 0 ]; then
      confirm_close
      problems="$(blockers)"
      if [ -n "$problems" ]; then
        sed 's/^/  /' <<<"$problems" >&2
        die "enable refused (see above); nothing was closed"
      fi
      close_topics "$text"
    fi
    wait_quiet || die "jcode processes are still running; the topics were closed, nothing else was changed. Stop the rest, then run enable again."
  else
    say "no open topic and no jcode process: nothing to close"
  fi
  say "settling ${SETTLE_SECS} s, then checking that no topic came back and no TUI is attached"
  sleep "$SETTLE_SECS"
  reopen_check "after the close" || die "a topic came back or a TUI attached after the close; nothing else was changed. Quit the TUI, close the topic again, then run enable again."

  mkdir -p "$CONF_DIR"
  HAD_ENV=0; PREV_ENV=""
  if [ -f "$ENV_FILE" ]; then HAD_ENV=1; PREV_ENV="$(cat "$ENV_FILE")"; fi
  HAD_DROPIN=0; PREV_DROPIN=""
  if [ -f "$DROPIN" ]; then HAD_DROPIN=1; PREV_DROPIN="$(cat "$DROPIN")"; fi

  write_dropin
  tmp="$ENV_FILE.tmp.$$"
  (umask 077; write_env_text >"$tmp")
  chmod 600 "$tmp"
  mv -f "$tmp" "$ENV_FILE"
  say "wrote $ENV_FILE"

  if ! "$HOST" ensure; then
    undo_enable
    die "bin/polianka-host ensure failed: env file and drop-in put back, live node not restarted"
  fi
  if ! reload_units; then
    undo_enable
    die "systemctl --user daemon-reload failed: env file and drop-in put back, live node not restarted"
  fi
  if ! "$RESTART"; then
    die "live restart failed (restart.sh tried its own release rollback); the env file and drop-in are kept, run: scripts/host-node-enable.sh rollback"
  fi
  health after || die "live node is not healthy after the restart; run: scripts/host-node-enable.sh rollback"
  deadline=$((SECONDS + 60)); edge=unknown
  say "waiting up to 60 s for the core to see edge $(hostname -s)-host"
  while :; do
    edge="$(edge_state)"
    [ "$edge" = up ] && break
    ((SECONDS < deadline)) || break
    sleep 3
  done
  [ "$edge" = up ] || die "the core does not see edge $(hostname -s)-host as up (state: $edge); check the core log, then run: scripts/host-node-enable.sh rollback"
  say "core sees edge $(hostname -s)-host: up"
  reopen_check "after the restart" || die "a topic came back while enable ran; the env file and drop-in are kept. Close the topic again, or run: scripts/host-node-enable.sh rollback"
  say "enabled: host node $("$HOST" status 2>/dev/null || echo unknown) (the count is jcode runs linked to the node, 0 until a jcode uses it)"
  say "note: an unused host node stops itself about 2 min after it starts (120 s boot grace, then host_idle_ms), so status says down until the next pjcode for a new folder starts it; that is normal"
}

rollback() {
  local n
  n="$(jcode_procs | wc -l)"
  if [ "$n" -gt 0 ]; then say "warning: $n jcode process(es) still running; rollback does not wait for them"; fi
  health before || true
  if [ -f "$ENV_FILE" ]; then rm -f "$ENV_FILE"; say "removed $ENV_FILE"; else say "env file already absent"; fi
  "$HOST" stop || say "warning: bin/polianka-host stop failed; the host node may still be up"
  say "host node: $("$HOST" status 2>/dev/null || echo unknown)"
  remove_dropin
  if ! reload_units; then die "systemctl --user daemon-reload failed; the drop-in is already removed, run: systemctl --user daemon-reload"; fi
  if ! "$RESTART"; then die "live restart failed (restart.sh tried its own release rollback); check with: scripts/restart.sh --check"; fi
  health after || die "live node is not healthy after the restart"
  say "rolled back"
}

case "${1:-check}" in
  check) check ;;
  enable) shift; enable "$@" ;;
  rollback) rollback ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
