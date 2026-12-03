#!/usr/bin/env bash
# Quitting a topic's TUI closes the topic once no other TUI of it is attached (bin/polianka-leave).
set -u
here="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/leave-test.XXXXXX")"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/presence"
cp "$here/bin/polianka-leave" "$tmp/bin/"
cat >"$tmp/bin/polianka" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$tmp/calls"
[[ -e "$tmp/refuse" && "\$1 \$2" == "topic attach" ]] && echo "migration window in progress since 10:00 (UTC)"
exit 0
EOF
chmod +x "$tmp/bin/polianka" "$tmp/bin/polianka-leave"
export POLIANKA_PRESENCE_TICK=0.1 POLIANKA_PRESENCE_TTL=3
fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

ticks_of() { local s; s="$(cat /proc/$1/stat)"; s="${s##*) }"; set -- $s; echo "${20}"; }
launch() { # launch <kill-signal> <presence-file>: a fake launcher, watched by polianka-leave, then ended with the signal
  sleep 60 & local pid=$!
  : >"$2"
  setsid -f "$tmp/bin/polianka-leave" "$pid" "$(ticks_of $pid)" "$tmp/presence" "$2" proj "$tmp" </dev/null >/dev/null 2>&1
  sleep 0.5
  kill "-$1" "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
}
# the stub logs heartbeats (topic attach) too: count only the closes
calls() { local n; n=$(grep -c '^topic close' "$tmp/calls" 2>/dev/null); echo "${n:-0}"; }
waitfor() { local n=0; while [[ $n -lt 40 ]]; do eval "$1" && return 0; sleep 0.1; n=$((n + 1)); done; return 1; }

# 1. the only TUI quits: the topic is closed, once
launch TERM "$tmp/presence/h.1"
waitfor '[[ $(calls) -ge 1 ]]' && [[ "$(grep -m1 '^topic close' "$tmp/calls")" == "topic close proj" ]] && ok "quit closes the topic" || bad "quit closes the topic"
grep -q '^topic attach proj ' "$tmp/calls" && ok "heartbeat renews the lease" || bad "heartbeat renews the lease"
sleep 0.5; [[ $(calls) -eq 1 ]] && ok "closed once" || bad "closed once ($(calls) calls)"
[[ ! -e "$tmp/presence/h.1" ]] && ok "presence file removed" || bad "presence file removed"

# 2. a launcher killed with -9 (crash, dropped terminal) is the same as a quit
rm -f "$tmp/calls"
launch KILL "$tmp/presence/h.2"
waitfor '[[ $(calls) -ge 1 ]]' && ok "kill -9 closes the topic" || bad "kill -9 closes the topic"

# 3. a second TUI of the same topic keeps it open
rm -f "$tmp/calls"
: >"$tmp/presence/other.9"
launch TERM "$tmp/presence/h.3"
sleep 1.2
[[ $(calls) -eq 0 ]] && ok "another attached TUI keeps the topic open" || bad "another attached TUI keeps the topic open"
rm -f "$tmp/presence/other.9"

# 4. a stale presence file (crashed host, older than the ttl) does not keep it open
rm -f "$tmp/calls"
: >"$tmp/presence/dead.1"; touch -d '1 minute ago' "$tmp/presence/dead.1"
launch TERM "$tmp/presence/h.4"
waitfor '[[ $(calls) -ge 1 ]]' && ok "a stale presence file does not keep it open" || bad "a stale presence file does not keep it open"

# 5. a `polianka` still opening a topic in this folder (marker, no presence file yet) is waited for, not closed under
rm -f "$tmp/calls"
marker="$tmp/opening-$(printf '%s' "$tmp" | cksum | cut -d' ' -f1)"
: >"$marker"
launch TERM "$tmp/presence/h.5"
sleep 1.2
[[ $(calls) -eq 0 ]] && ok "an opening in flight holds the close back" || bad "an opening in flight holds the close back"
: >"$tmp/presence/new.1"; rm -f "$marker"
sleep 1.2
[[ $(calls) -eq 0 ]] && ok "the new presence file then keeps the topic open" || bad "the new presence file then keeps the topic open"
rm -f "$tmp/presence/new.1"

# 6. a heartbeat refused with "migration window" stops the heartbeat for good (one refused attach, no more)
rm -f "$tmp/calls"; : >"$tmp/refuse"
sleep 60 & lp=$!
: >"$tmp/presence/h.6"
setsid -f "$tmp/bin/polianka-leave" "$lp" "$(ticks_of $lp)" "$tmp/presence" "$tmp/presence/h.6" proj "$tmp" </dev/null >/dev/null 2>&1
sleep 1.5
n=$(grep -c '^topic attach' "$tmp/calls" 2>/dev/null); n=${n:-0}
kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
[[ $n -ge 1 && $n -le 2 ]] && ok "a window refusal stops the heartbeat ($n attach)" || bad "a window refusal stops the heartbeat ($n attach calls)"
rm -f "$tmp/refuse"

exit $fail
