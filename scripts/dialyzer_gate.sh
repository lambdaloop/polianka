#!/usr/bin/env bash
# Non-blocking Dialyzer gate: fails only on warnings that are not in scripts/dialyzer_baseline.txt.
# Not part of scripts/ci.sh (the PLT build is slow); run it with `pixi run dialyzer` or on its own.
#   scripts/dialyzer_gate.sh            compare with the baseline, exit 1 on new warnings
#   scripts/dialyzer_gate.sh --update   rewrite the baseline from the current warnings
# The PLT lives in _build/plt/ (OTP apps, elixir and every dependency); it is rebuilt only when missing.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test LANG=C.UTF-8
ELIXIR_LIB="$(elixir -e 'IO.puts(:code.lib_dir(:elixir))')"
export ERL_LIBS="$(dirname "$ELIXIR_LIB")"

BASELINE=scripts/dialyzer_baseline.txt
PLT=_build/plt/dialyzer.plt
OUT=_build/plt/dialyzer.out
mkdir -p _build/plt

echo "== compile (debug info is needed by dialyzer)"
mix compile

if [ ! -f "$PLT" ]; then
  echo "== build PLT (erts kernel stdlib compiler elixir + deps), this takes several minutes once"
  DEPS=()
  for d in _build/$MIX_ENV/lib/*/ebin; do
    case "$d" in */polianka/ebin) ;; *) DEPS+=("$d") ;; esac
  done
  dialyzer --build_plt --output_plt "$PLT" --apps erts kernel stdlib compiler elixir mix -r "${DEPS[@]}" || [ $? -eq 2 ]
fi

echo "== dialyzer on polianka"
set +e
dialyzer --plt "$PLT" --no_check_plt -r "_build/$MIX_ENV/lib/polianka/ebin" --output "$OUT" > "$OUT.log" 2>&1
rc=$?
set -e
# 0 = no warnings, 2 = warnings, anything else is a real failure
if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then
  tail -20 "$OUT.log"
  echo "dialyzer failed with exit $rc" >&2
  exit "$rc"
fi

# one line per warning: join continuation lines, drop line:col numbers so edits that move code stay green
normalize() {
  awk '/^[^ \t]/ { if (line != "") print line; line = $0; next } { sub(/^[ \t]+/, " "); line = line $0 } END { if (line != "") print line }' "$1" |
    sed -E 's/^([^:]+):[0-9]+(:[0-9]+)?:/\1:/; s/[ \t]+/ /g' | sort
}
normalize "$OUT" > "$OUT.norm"
echo "dialyzer: $(wc -l < "$OUT.norm") warning(s)"

if [ "${1:-}" = "--update" ]; then
  cp "$OUT.norm" "$BASELINE"
  echo "baseline written: $BASELINE"
  exit 0
fi

[ -f "$BASELINE" ] || { echo "no baseline: run with --update first" >&2; exit 1; }
# count-aware comparison: a warning repeated more often than in the baseline is new
NEW="$(comm -13 "$BASELINE" "$OUT.norm" || true)"
if [ -n "$NEW" ]; then
  echo "dialyzer: new warnings beyond $BASELINE:" >&2
  echo "$NEW" >&2
  exit 1
fi
echo "dialyzer gate ok (no new warnings)"
