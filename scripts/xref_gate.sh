#!/usr/bin/env bash
# Item 19: xref cycle gate and unused lock entry check.
# Fails when `mix xref graph --format cycles` puts a file in a cycle that
# is not listed in scripts/xref_cycles_baseline.txt (one file per line, the set
# of files that sit in any cycle today), or when mix.lock has unused entries.
# Comparing files, not whole cycles, keeps the gate stable when an existing cycle grows.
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
  /^ +lib\// { gsub(/^ +| *\(.*\)$/, ""); print }' | sort -u > "$NORM"

if [ "${1:-}" = "--update" ]; then
  cp "$NORM" "$BASE"
  echo "xref cycles baseline written: $(wc -l < "$BASE") files in cycles"
else
  NEW=$(comm -13 "$BASE" "$NORM" || true)
  if [ -n "$NEW" ]; then
    echo "xref gate FAIL: file(s) newly in a dependency cycle, not in $BASE:"
    echo "$NEW" | sed 's/^/  /'
    exit 1
  fi
  echo "xref cycles ok ($(wc -l < "$NORM") files in cycles, all in baseline)"
fi

mix deps.unlock --check-unused
echo "deps.unlock --check-unused ok"
