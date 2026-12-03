#!/usr/bin/env bash
# topic-node-c5.sh: gate C5 of the topic node plan. N idle topic nodes of one release run side by side; each
# must answer on cli.sock in under 5 s and stay under 300 MB RSS. Prints a table and exits 0 only when every
# node passes. It starts real nodes: run it only through an approved run, on a built release, with a scratch
# topics dir on local disk (never the live one).
#   POLIANKA_RELEASE      the release's bin/polianka (required)
#   C5_TOPICS_DIR         scratch topics dir (default: a new dir under /nvme1/$USER/polianka-c5 or $TMPDIR)
#   C5_NODES              number of nodes (default 18)
#   C5_OPEN_MS            open limit in ms (default 5000)
#   C5_RSS_MB             RSS limit in MB (default 300)
#   C5_SETTLE             seconds to let the nodes idle before reading RSS (default 10)
#   C5_OUT                also write the table to this file
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
N="${C5_NODES:-18}"
OPEN_MS="${C5_OPEN_MS:-5000}"
RSS_MB="${C5_RSS_MB:-300}"
SETTLE="${C5_SETTLE:-10}"
: "${POLIANKA_RELEASE:?POLIANKA_RELEASE (the release bin/polianka) is required}"
base="/nvme1/${USER:-$(id -un)}"
[[ -d "$base" && -w "$base" ]] || base="${TMPDIR:-/tmp}"
TOPICS="${C5_TOPICS_DIR:-$(mktemp -d "$base/polianka-c5.XXXXXX")}"
export POLIANKA_TOPICS_DIR="$TOPICS" POLIANKA_RELEASE
NODE="$ROOT/bin/polianka-node"
holders=()
ids=()

cleanup() {
  for id in "${ids[@]}"; do "$NODE" stop "$id" >/dev/null 2>&1 || true; done
  for p in "${holders[@]}"; do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

declare -A open_ms os_pid
for i in $(seq 1 "$N"); do
  id="c5_$(printf '%02d' "$i")"
  ids+=("$id")
  sleep 3600 &
  holders+=("$!")
  t0=$(now_ms)
  "$NODE" ensure "$id" --pid "$!" --kind headless >/dev/null 2>&1
  open_ms[$id]=$(( $(now_ms) - t0 ))
done

sleep "$SETTLE"

fail=0
vm=""
out="$(printf '%-8s %9s %9s %s\n' node open_ms rss_mb verdict)"
for id in "${ids[@]}"; do
  st=$("$NODE" status "$id" 2>/dev/null)
  pid=$(jq -r '.os_pid // empty' <<<"$st")
  [[ -z "$vm" ]] && vm="vm $id: $(jq -c '.vm // empty' <<<"$st")"
  rss_kb=0
  [[ -n "$pid" && -r "/proc/$pid/status" ]] && rss_kb=$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status")
  rss_mb=$(( rss_kb / 1024 ))
  verdict=ok
  if [[ -z "$pid" || "$rss_kb" -eq 0 ]]; then verdict="down"; fail=1
  elif (( rss_mb >= RSS_MB )); then verdict="rss over $RSS_MB MB"; fail=1; fi
  if (( ${open_ms[$id]} >= OPEN_MS )); then verdict="$verdict open over $OPEN_MS ms"; fail=1; fi
  out+="$(printf '%-8s %9s %9s %s\n' "$id" "${open_ms[$id]}" "$rss_mb" "$verdict")"$'\n'
done
out+="$vm"$'\n'
out+="C5 $([[ $fail -eq 0 ]] && echo PASS || echo FAIL): $N nodes, open < $OPEN_MS ms, rss < $RSS_MB MB (topics dir $TOPICS)"
echo "$out"
[[ -n "${C5_OUT:-}" ]] && echo "$out" > "$C5_OUT"
exit "$fail"
