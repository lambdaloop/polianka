#!/usr/bin/env bash
# scripts/host-node-enable.sh: enable closes the open topics and waits for their jcode processes before it proceeds;
# check stays read-only. Needs a throwaway core on port 18452 (start it first with scripts/loadtest/run.sh up <run-dir>
# 18452 <llm-port>): the health checks go to it. Everything else is a fake that logs its calls: the topic CLI, the
# release rpc (open topics and edge), bin/polianka-host, the restart and systemctl. Jcode processes are sleep processes
# with the test argv0 "hne-fake-jcode-*", so no live process is matched. HOME, the XDG config and the unit dir are
# under the temp dir. Never run this against the live node (ports 8442 and 8452 are refused).
set -u
here="$(cd "$(dirname "$0")/../.." && pwd)"
script="$here/scripts/host-node-enable.sh"
PORT="${POLIANKA_HOST_TEST_PORT:-18452}"
case "$PORT" in 8442|8452) echo "refusing live port $PORT"; exit 2 ;; esac
curl -fsS -m 3 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 || { echo "no throwaway core on $PORT (start scripts/loadtest/run.sh up first)"; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/hne-test.XXXXXX")"
export HNE_TMP="$tmp"
pids="$tmp/pids"
: >"$pids"
kill_fakes() { if [ -s "$pids" ]; then kill $(cat "$pids") 2>/dev/null; wait 2>/dev/null; fi; : >"$pids"; }
trap 'kill_fakes; rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" POLIANKA_HOST_UNIT_DIR="$tmp/units"
export POLIANKA_HOST_JCODE_MATCH='^hne-fake-jcode' POLIANKA_HOST_CLI="$tmp/bin/polianka" POLIANKA_HOST_BIN="$tmp/bin/polianka-host"
export POLIANKA_RELEASE="$tmp/bin/rel" POLIANKA_HOST_RESTART="$tmp/bin/restart" POLIANKA_HOST_SYSTEMCTL="$tmp/bin/systemctl"
export POLIANKA_PRESENCE_DIR="$tmp/presence" POLIANKA_HOST_SETTLE_SECS=0
mkdir -p "$HOME" "$XDG_CONFIG_HOME/polianka" "$tmp/units" "$tmp/bin" "$tmp/data" "$tmp/state" "$tmp/folders/alpha" "$tmp/folders/beta"
printf 'tok\n' >"$XDG_CONFIG_HOME/polianka/host-node.token"
printf 'cookie\n' >"$tmp/data/cookie"
printf '[Service]\nEnvironment=POLIANKA_PORT=%s\nEnvironment=POLIANKA_DATA=%s\n' "$PORT" "$tmp/data" >"$tmp/units/polianka-elixir.service"

cat >"$tmp/bin/polianka" <<'EOF'
#!/usr/bin/env bash
# fake topic CLI: `topic close <id>` stops that topic's fake sessions unless the topic is marked stuck, then drops it
echo "$PWD topic-cli $*" >>"$HNE_TMP/calls"
if [ "${1:-}" = topic ] && [ "${2:-}" = close ]; then
  id="$3"
  if [ -s "$HNE_TMP/state/$id.pids" ] && [ ! -e "$HNE_TMP/state/$id.stuck" ]; then kill $(cat "$HNE_TMP/state/$id.pids") 2>/dev/null; fi
  grep -v -F "topic|$id|" "$HNE_TMP/state/open" >"$HNE_TMP/state/open.new" || true
  mv -f "$HNE_TMP/state/open.new" "$HNE_TMP/state/open"
  echo "closed topic $id: stopped"
  # a manager relaunched after the close: the topic is open again one second later (state/<id>.relaunch holds its line)
  if [ -e "$HNE_TMP/state/$id.relaunch" ]; then ( sleep 1; cat "$HNE_TMP/state/$id.relaunch" >>"$HNE_TMP/state/open" ) >/dev/null 2>&1 & fi
fi
EOF
cat >"$tmp/bin/rel" <<'EOF'
#!/usr/bin/env bash
# fake release rpc: lists the open topics, answers the edge; fails when state/rpc-fail exists
echo "rel $*" >>"$HNE_TMP/calls"
[ -e "$HNE_TMP/state/rpc-fail" ] && exit 1
case "${2:-}" in
  *Polianka.Edge.Runtime.sessions*) cat "$HNE_TMP/state/open" 2>/dev/null || true ;;
  *EdgeLink.Core.edges*) if [ -e "$HNE_TMP/state/edge-down" ]; then echo "EDGE down"; else echo "EDGE up"; fi ;;
esac
EOF
cat >"$tmp/bin/polianka-host" <<'EOF'
#!/usr/bin/env bash
echo "host $*" >>"$HNE_TMP/calls"
case "${1:-}" in status) echo down ;; stop) echo stopped ;; esac
EOF
cat >"$tmp/bin/restart" <<'EOF'
#!/usr/bin/env bash
# fake restart: a topic that comes back with the restart (state/reopen-on-restart holds its line)
echo "restart" >>"$HNE_TMP/calls"
[ -e "$HNE_TMP/state/reopen-on-restart" ] && cat "$HNE_TMP/state/reopen-on-restart" >>"$HNE_TMP/state/open"
exit 0
EOF
cat >"$tmp/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$HNE_TMP/calls"
EOF
chmod +x "$tmp/bin/"*

fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

# reset: two open topics (alpha 2 sessions, beta 1 session), no fake process yet
reset() {
  kill_fakes
  rm -rf "$tmp/state" "$tmp/calls" "$tmp/presence" "$XDG_CONFIG_HOME/polianka/host-node.env" "$tmp/units/polianka-elixir.service.d"
  mkdir -p "$tmp/state"
  printf 'topic|t_ALPHA0001|%s|alpha|2\ntopic|t_BETA00001|%s|beta|1\n' "$tmp/folders/alpha" "$tmp/folders/beta" >"$tmp/state/open"
  : >"$tmp/calls"
}
# fake_session TOPIC TAG: a sleep process with the test argv0, recorded as one of the topic's sessions
fake_session() {
  bash -c 'exec -a "hne-fake-jcode-$1" sleep 1000' _ "$2" &
  echo "$!" >>"$pids"
  echo "$!" >>"$tmp/state/$1.pids"
}
alive_fakes() { ps -u "$(id -u)" -o args= | grep -c '^hne-fake-jcode' || true; }
env_file() { echo "$XDG_CONFIG_HOME/polianka/host-node.env"; }
dropin() { echo "$tmp/units/polianka-elixir.service.d/host-node.conf"; }

# 1. check lists the topics and processes and changes nothing
reset
fake_session t_ALPHA0001 a1; fake_session t_ALPHA0001 a2; fake_session t_BETA00001 b1
out="$(timeout 60 bash "$script" check 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "check exits 0 with the topics open" || bad "check exits 0 (rc $rc): $out"
grep -q 'open topics:     2 (3 session(s))' <<<"$out" && ok "check counts 2 topics, 3 sessions" || bad "check counts topics: $out"
grep -q '(topic t_ALPHA0001)' <<<"$out" && ok "check names the topic and its folder" || bad "check names topics"
grep -q 'jcode processes: 3 running' <<<"$out" && ok "check counts the 3 jcode processes" || bad "check counts processes"
grep -q 'verdict: clear to enable' <<<"$out" && ok "check verdict is clear" || bad "check verdict: $out"
grep -q 'topic-cli' "$tmp/calls" && bad "check closed a topic" || ok "check closed nothing"
[ "$(alive_fakes)" = 3 ] && ok "check left the 3 processes running" || bad "check left processes running"
[ ! -e "$(env_file)" ] && [ ! -e "$(dropin)" ] && ok "check wrote no env file or drop-in" || bad "check wrote files"

# 2. enable without --yes and without a typed close refuses and closes nothing
reset
fake_session t_ALPHA0001 a1; fake_session t_BETA00001 b1
out="$(timeout 60 bash "$script" enable </dev/null 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'not confirmed; nothing was closed' <<<"$out" && ok "enable without confirmation refuses" || bad "enable without confirmation: rc $rc $out"
grep -q 'quit the TUI on each topic' <<<"$out" && ok "the confirmation says to quit the TUI first" || bad "confirmation text: $out"
echo yes | timeout 60 bash "$script" enable >/dev/null 2>&1; rc=$?
[ "$rc" = 1 ] && ok "a typed word other than close refuses" || bad "typed yes accepted (rc $rc)"
grep -q 'topic-cli' "$tmp/calls" && bad "refused enable still closed topics" || ok "refused enable closed nothing"
[ "$(alive_fakes)" = 2 ] && ok "refused enable left the processes running" || bad "refused enable touched processes"
[ ! -e "$(env_file)" ] && ok "refused enable wrote no env file" || bad "refused enable wrote the env file"

# 3. enable --yes closes each topic from its folder, waits for the processes, then proceeds
reset
fake_session t_ALPHA0001 a1; fake_session t_ALPHA0001 a2; fake_session t_BETA00001 b1
out="$(POLIANKA_HOST_WAIT_SECS=20 timeout 120 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "enable --yes exits 0" || bad "enable --yes rc $rc: $out"
grep -q "$tmp/folders/alpha topic-cli topic close t_ALPHA0001" "$tmp/calls" && ok "alpha closed from its folder" || bad "alpha close call"
grep -q "$tmp/folders/beta topic-cli topic close t_BETA00001" "$tmp/calls" && ok "beta closed from its folder" || bad "beta close call"
[ "$(alive_fakes)" = 0 ] && ok "all fake jcode processes gone after the close" || bad "processes left: $(alive_fakes)"
closeline="$(grep -n 'topic-cli topic close' "$tmp/calls" | tail -1 | cut -d: -f1)"
restartline="$(grep -n '^restart' "$tmp/calls" | cut -d: -f1)"
[ -n "$closeline" ] && [ -n "$restartline" ] && [ "$closeline" -lt "$restartline" ] && ok "topics closed before the restart" || bad "order of close and restart"
grep -q 'core sees edge' <<<"$out" && ok "enable reached the edge check" || bad "enable did not finish: $out"
[ "$(stat -c %a "$(env_file)" 2>/dev/null)" = 600 ] && ok "env file written with mode 600" || bad "env file mode"
[ -e "$(dropin)" ] && ok "drop-in written" || bad "drop-in missing"
grep -q '^host ensure' "$tmp/calls" && ok "host node ensure ran" || bad "host ensure not called"

# 4. rollback still puts the env file and drop-in back
out="$(timeout 120 bash "$script" rollback 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ ! -e "$(env_file)" ] && [ ! -e "$(dropin)" ] && ok "rollback removes the env file and drop-in" || bad "rollback rc $rc: $out"

# 5. a session that does not stop: enable lists it, stops with exit 1, kills nothing, restarts nothing
reset
touch "$tmp/state/t_ALPHA0001.stuck"
fake_session t_ALPHA0001 a1; fake_session t_BETA00001 b1
out="$(POLIANKA_HOST_WAIT_SECS=4 timeout 120 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 1 ] && ok "a surviving process stops enable with exit 1" || bad "survivor rc $rc: $out"
grep -q 'still running after 4 s (not killed' <<<"$out" && grep -q 'hne-fake-jcode-a1' <<<"$out" && ok "survivor is listed by name" || bad "survivor list: $out"
[ "$(alive_fakes)" = 1 ] && ok "the survivor was not killed" || bad "survivor state: $(alive_fakes)"
grep -q '^restart' "$tmp/calls" && bad "restart ran after a survivor" || ok "no restart after a survivor"
[ ! -e "$(env_file)" ] && ok "no env file after a survivor" || bad "env file written after a survivor"
kill_fakes

# 6. a jcode session as a parent refuses before any close
reset
fake_session t_ALPHA0001 a1
( exec -a hne-fake-jcode-shell bash -c 'bash "$1" enable --yes; exit $?' _ "$script" ) >"$tmp/out6" 2>&1; rc=$?
[ "$rc" = 1 ] && grep -q 'runs inside a jcode session' "$tmp/out6" && ok "enable under a jcode parent refuses" || bad "jcode parent rc $rc: $(cat "$tmp/out6")"
grep -q 'topic-cli' "$tmp/calls" && bad "jcode parent case closed a topic" || ok "jcode parent case closed nothing"
kill_fakes

# 7. an unreadable topic list refuses before any close
reset
fake_session t_ALPHA0001 a1
touch "$tmp/state/rpc-fail"
out="$(timeout 60 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'could not list the open topics' <<<"$out" && ok "failed topic listing refuses" || bad "rpc failure rc $rc: $out"
grep -q 'topic-cli' "$tmp/calls" && bad "rpc failure still closed topics" || ok "rpc failure closed nothing"
kill_fakes

# 8. nothing open and no process: enable goes straight on
reset
rm -f "$tmp/state/open"; : >"$tmp/state/open"
out="$(timeout 120 bash "$script" enable 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q 'nothing to close' <<<"$out" && ok "empty system enables without a prompt" || bad "empty enable rc $rc: $out"
timeout 120 bash "$script" rollback >/dev/null 2>&1

# 9. a TUI attached to a topic: the real bin/polianka-leave keeps its presence fresh (a fake launcher stands in for the TUI).
#    check and enable refuse with nothing closed; once the TUI quits, its watcher closes the topic and enable goes on
reset
fake_session t_ALPHA0001 a1
cp "$here/bin/polianka-leave" "$tmp/bin/polianka-leave"; chmod +x "$tmp/bin/polianka-leave"
sleep 1000 & tui=$!; echo "$tui" >>"$pids"
s="$(cat "/proc/$tui/stat")"; s="${s##*) }"; set -- $s; ticks="${20}"; set --
pdir="$tmp/presence/key-alpha"; mkdir -p "$pdir"; pfile="$pdir/testhost.$tui"; : >"$pfile"
( POLIANKA_PRESENCE_TICK=0.2 "$tmp/bin/polianka-leave" "$tui" "$ticks" "$pdir" "$pfile" t_ALPHA0001 "$tmp/folders/alpha" ) >/dev/null 2>&1 &
watcher=$!; echo "$watcher" >>"$pids"
sleep 1
out="$(timeout 60 bash "$script" check 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'a jcode TUI is attached' <<<"$out" && grep -q 'verdict: refused' <<<"$out" && ok "check refuses while a TUI is attached" || bad "check with TUI rc $rc: $out"
out="$(POLIANKA_HOST_WAIT_SECS=5 timeout 60 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'a jcode TUI is attached' <<<"$out" && ok "enable refuses while a TUI is attached" || bad "enable with TUI rc $rc: $out"
grep -q 'topic-cli topic close' "$tmp/calls" && bad "a topic was closed under a live TUI" || ok "nothing was closed under a live TUI"
[ "$(alive_fakes)" = 1 ] && ok "the session under the TUI kept running" || bad "session under TUI: $(alive_fakes)"
[ ! -e "$(env_file)" ] && ok "no env file while a TUI is attached" || bad "env file written under a TUI"
kill "$tui" 2>/dev/null; wait "$watcher" 2>/dev/null
grep -q 'topic-cli topic close t_ALPHA0001' "$tmp/calls" && ok "the TUI's watcher closed its topic after the quit" || bad "watcher did not close the topic: $(cat "$tmp/calls")"
out="$(POLIANKA_HOST_WAIT_SECS=20 timeout 120 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "enable goes on once the TUI has quit" || bad "enable after the quit rc $rc: $out"
timeout 120 bash "$script" rollback >/dev/null 2>&1
kill_fakes

# 10. the topic comes back after the close with no TUI (its manager relaunched): enable stops after the settle, writes nothing
reset
fake_session t_ALPHA0001 a1
echo "topic|t_ALPHA0001|$tmp/folders/alpha|alpha|1" >"$tmp/state/t_ALPHA0001.relaunch"
out="$(POLIANKA_HOST_SETTLE_SECS=3 POLIANKA_HOST_WAIT_SECS=20 timeout 120 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'came back or a TUI attached after the close' <<<"$out" && ok "a topic that comes back stops enable after the settle" || bad "reopen after close rc $rc: $out"
grep -q 'topic-cli topic close t_ALPHA0001' "$tmp/calls" && ok "the topic was closed before it came back" || bad "close call missing"
[ ! -e "$(env_file)" ] && [ ! -e "$(dropin)" ] && ok "no env file or drop-in written when the topic came back" || bad "files written after a reopen"
grep -q '^restart\|^host ensure' "$tmp/calls" && bad "restart or ensure ran after a reopen" || ok "no restart or ensure after a reopen"
kill_fakes

# 11. a TUI attaches while enable settles (a new open): enable stops before any file is written
reset
fake_session t_ALPHA0001 a1
( sleep 2; mkdir -p "$tmp/presence/key-late"; echo x >"$tmp/presence/key-late/testhost.4242424" ) >/dev/null 2>&1 &
out="$(POLIANKA_HOST_SETTLE_SECS=4 POLIANKA_HOST_WAIT_SECS=20 timeout 120 bash "$script" enable --yes 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'a jcode TUI is attached (after the close)' <<<"$out" && ok "a TUI that attaches during the settle stops enable" || bad "TUI during settle rc $rc: $out"
[ ! -e "$(env_file)" ] && ok "no env file when a TUI attached during the settle" || bad "env file written during the settle"
kill_fakes

# 12. a topic that comes back with the live restart: enable exits 1 and keeps the files for rollback
reset
rm -f "$tmp/state/open"; : >"$tmp/state/open"
echo "topic|t_ALPHA0001|$tmp/folders/alpha|alpha|1" >"$tmp/state/reopen-on-restart"
out="$(timeout 120 bash "$script" enable 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'came back while enable ran' <<<"$out" && ok "a topic back after the restart fails enable" || bad "restart reopen rc $rc: $out"
[ -e "$(env_file)" ] && ok "the env file is kept for rollback after a restart reopen" || bad "env file gone after a restart reopen"
timeout 120 bash "$script" rollback >/dev/null 2>&1

echo "---"
if [ "$fail" = 0 ]; then echo "all host-node-enable checks passed"; else echo "host-node-enable checks FAILED"; fi
exit "$fail"
