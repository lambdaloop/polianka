#!/usr/bin/env bash
# Item 19: xref cycle gate and unused lock entry check.
# Fails when `mix xref graph --format cycles` shows a cycle that is not in
# scripts/xref_cycles_baseline.txt, or when mix.lock has unused entries.
# `mix xref unreachable` is a no-op since Elixir 1.20 (the compiler reports
# undefined and unreachable calls), so ci.sh's compile --warnings-as-errors covers it.
# Usage: scripts/xref_gate.sh [--update]
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV="${MIX_ENV:-test}"
BASE=scripts/xref_cycles_baseline.txt
NORM=$(mktemp)
trap 'rm -f "$NORM"' EXIT

mix xref graph --format cycles | awk '
  /^Cycle of length/ { if (n) print line; line = ""; n = 1; next }
  /^ +lib\// { gsub(/^ +| *\(.*\)$/, ""); line = line (line == "" ? "" : ",") $0 }
  END { if (n) print line }' | sort > "$NORM"

if [ "${1:-}" = "--update" ]; then
  cp "$NORM" "$BASE"
  echo "xref cycles baseline written: $(wc -l < "$BASE") cycles"
else
  NEW=$(comm -13 "$BASE" "$NORM" || true)
  if [ -n "$NEW" ]; then
    echo "xref gate FAIL: new dependency cycle(s) not in $BASE:"
    echo "$NEW" | tr ',' '\n' | sed 's/^/  /'
    exit 1
  fi
  echo "xref cycles ok ($(wc -l < "$NORM") cycles, all in baseline)"
fi

mix deps.unlock --check-unused
echo "deps.unlock --check-unused ok"
