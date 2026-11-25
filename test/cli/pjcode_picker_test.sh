#!/usr/bin/env bash
# bin/pjcode picker against a fake polianka: run with `bash test/cli/pjcode_picker_test.sh`
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pjcode-XXXXXX")"; trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/polianka" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2" == "topic list" && -n "${FAKE_FAIL:-}" ]]; then echo "hub unreachable" >&2; exit 7
elif [[ "$1 $2" == "topic list" ]]; then printf '%s\n' "${FAKE_LIST:-}"; else echo "OPEN $3"; fi
EOF
chmod +x "$tmp/polianka"
run() { (cd "$tmp" && printf '%s\n' "$1" >"$tmp/in" && : >"$tmp/out" && FAKE_LIST="$2" PJCODE_POLIANKA="$tmp/polianka" PJCODE_TTY_IN="$tmp/in" PJCODE_TTY_OUT="$tmp/out" "$here/bin/pjcode"); }
fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok - $1"; else echo "FAIL - $1: got [$2] want [$3]"; fail=1; fi; }
list=$'motobs\telixir\tidle\t2026-11-23T10:00\nold-one\tts\tidle\t2026-11-20T10:00'
check "number picks an existing topic" "$(run 2 "$list")" "OPEN old-one"
check "enter picks the newest" "$(run "" "$list")" "OPEN motobs"
check "a typed name creates that topic" "$(run "My New Topic!" "$list")" "OPEN my-new-topic"
check "no topics: enter uses the folder name" "$(run "" "")" "OPEN $(basename "$tmp" | tr -cs 'A-Za-z0-9' '-' | sed 's/^-*//; s/-*$//' | tr 'A-Z' 'a-z')"
grep -q "1) motobs" <(run 1 "$list" >/dev/null; cat "$tmp/out") && echo "ok - list shown" || { echo "FAIL - list shown"; fail=1; }
check "a slug skips the picker" "$(cd "$tmp" && PJCODE_POLIANKA="$tmp/polianka" "$here/bin/pjcode" given)" "OPEN given"
check "the old name still works" "$(cd "$tmp" && PJCODE_POLIANKA="$tmp/polianka" "$here/bin/polianka-jcode" given)" "OPEN given"
# topics --json: rows equal the fake `topic list` of the folder (parity with the old jcode discovery)
want='[{"name": "motobs", "label": "motobs", "detail": "elixir idle 2026-11-23T10:00", "cwd": "'"$(cd "$tmp" && pwd)"'"}, {"name": "old-one", "label": "old-one", "detail": "ts idle 2026-11-20T10:00", "cwd": "'"$(cd "$tmp" && pwd)"'"}]'
check "topics --json rows" "$(cd "$tmp" && FAKE_LIST="$list" PJCODE_POLIANKA="$tmp/polianka" "$here/bin/pjcode" topics --json)" "$want"
check "topics --json --cwd" "$(FAKE_LIST="" PJCODE_POLIANKA="$tmp/polianka" "$here/bin/pjcode" topics --json --cwd "$tmp")" "[]"
check "nesting guard refuses" "$(cd "$tmp" && POLIANKA_JCODE_MANAGER_TOPIC=x PJCODE_POLIANKA="$tmp/polianka" "$here/bin/pjcode" given 2>&1 || true)" "pjcode: you are already in a topic manager; exit it to open another topic."
# a failing hub stops the picker with the hub's error and never offers to create a topic
out="$(cd "$tmp" && printf '\n' >"$tmp/in" && : >"$tmp/out" && FAKE_FAIL=1 PJCODE_POLIANKA="$tmp/polianka" PJCODE_TTY_IN="$tmp/in" PJCODE_TTY_OUT="$tmp/out" "$here/bin/pjcode" 2>&1)" && rc=0 || rc=$?
check "failed hub: exit code 1" "$rc" "1"
check "failed hub: error shown" "$out" "hub unreachable"
check "failed hub: no picker offered" "$(grep -c 'none yet' "$tmp/out" || true)" "0"
# an out-of-range pick is refused, nothing is opened
out="$(run 9 "$list" 2>&1)" && rc=0 || rc=$?
check "out-of-range pick: exit 2" "$rc" "2"
check "out-of-range pick: message" "$out" "pjcode: no topic number 9 (1-2)"
exit $fail
