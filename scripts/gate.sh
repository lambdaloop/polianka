#!/usr/bin/env bash
# In-sandbox gate: `mix lint`, then the tests this branch affects. Needs no host command and no approval.
#
#   scripts/gate.sh                 lint, then scripts/affected_tests.py main (the full suite when it says so)
#   scripts/gate.sh test/a_test.exs run lint, then exactly these test files
#   scripts/gate.sh --lint-only     lint only
#
# Why it works in the sandbox: mix and hex need a writable MIX_HOME/HEX_HOME, and `deps/` and `_build/` must be
# writable (deps compile writes into deps/), so they live on local disk under $TMPDIR, copied or built there.
# The checkout's `deps` and `_build` are read-only from a session, so they are never linked into a worktree.
# Logs go to tmp/gate-lint.log and tmp/gate-test.log. Exit 0 only when lint and the tests pass.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
MAIN=$(dirname "$(cd "$(git rev-parse --git-common-dir)" && pwd)")
export TMPDIR="${TMPDIR:-/tmp}"
KEY=$(printf '%s' "$ROOT" | md5sum | cut -c1-16)
LOCAL="$TMPDIR/polianka-gate-$KEY"
mkdir -p "$LOCAL" || exit 2

lint_only=0
if [ "${1:-}" = "--lint-only" ]; then lint_only=1; shift; fi

# 1. toolchain: the pixi env of the checkout (read-only is fine: mix only reads it)
[ -e "$ROOT/.pixi" ] || ln -s "$MAIN/.pixi" "$ROOT/.pixi"
export PATH="$ROOT/.pixi/envs/default/bin:$PATH"
command -v mix >/dev/null || { echo "gate: mix not found under $ROOT/.pixi/envs/default/bin" >&2; exit 2; }

# 2. hex and mix homes: writable copies of the checkout's archives (no network, so no fetch)
for h in mix hex; do
  if [ ! -d "$LOCAL/$h" ]; then
    rm -rf "$LOCAL/$h.partial" && cp -r "$MAIN/var/$h" "$LOCAL/$h.partial" 2>/dev/null
    mv "$LOCAL/$h.partial" "$LOCAL/$h" || { echo "gate: cannot seed $h home" >&2; exit 2; }
  fi
done
export MIX_HOME="$LOCAL/mix" HEX_HOME="$LOCAL/hex" MIX_ENV=test

# 3. deps: a writable copy of the checkout's deps (deps compile writes into them)
if [ ! -d "$LOCAL/deps" ]; then
  rm -rf "$LOCAL/deps.partial" && cp -r "$MAIN/deps" "$LOCAL/deps.partial" 2>/dev/null
  mv "$LOCAL/deps.partial" "$LOCAL/deps" || { echo "gate: cannot copy deps" >&2; exit 2; }
fi

# 4. links from the worktree to local disk: deps, _build and tmp (tmp is local, so NFS fsync is not on the test path)
mkdir -p "$LOCAL/_build" "$LOCAL/tmp"
link() { # link <name> <target>: replace a stale link, keep a real directory
  if [ -L "$ROOT/$1" ] && [ "$(readlink "$ROOT/$1")" != "$2" ]; then rm -f "$ROOT/$1"; fi
  if [ ! -e "$ROOT/$1" ]; then ln -s "$2" "$ROOT/$1"; fi
}
# mix links _build/<env>/lib/polianka/priv to ../../../../priv, which resolves to $LOCAL/priv: point it at the worktree's priv
if [ "$(readlink "$LOCAL/priv")" != "$ROOT/priv" ]; then rm -f "$LOCAL/priv"; ln -s "$ROOT/priv" "$LOCAL/priv"; fi
link deps "$LOCAL/deps"
link _build "$LOCAL/_build"
link tmp "$LOCAL/tmp"
rm -f "$ROOT/tmp/gate-stamp.json"

# 5. lint
mix lint > "$ROOT/tmp/gate-lint.log" 2>&1
lint_rc=$?
echo "gate: lint exit $lint_rc (log tmp/gate-lint.log)"
if [ "$lint_only" = 1 ]; then exit "$lint_rc"; fi

# 6. tests: the named files, else the files this branch affects, else the full suite
if [ "$#" -gt 0 ]; then
  files=("$@")
  mix test "${files[@]}" > "$ROOT/tmp/gate-test.log" 2>&1
  test_rc=$?
else
  picked=$(python3 scripts/affected_tests.py main 2> "$ROOT/tmp/gate-affected.reason"); pick_rc=$?
  case "$pick_rc" in
    0) if [ -z "$picked" ]; then
         # nothing selected is never a pass: run the full suite
         echo "gate: no test file selected ($(cat "$ROOT/tmp/gate-affected.reason" 2>/dev/null)): running the full suite"
         mix test > "$ROOT/tmp/gate-test.log" 2>&1; test_rc=$?
       else
         # shellcheck disable=SC2086
         mix test $picked > "$ROOT/tmp/gate-test.log" 2>&1; test_rc=$?
       fi ;;
    3) mix test > "$ROOT/tmp/gate-test.log" 2>&1; test_rc=$? ;;
    *) echo "gate: affected_tests.py failed ($pick_rc): $(cat "$ROOT/tmp/gate-affected.reason")" >&2; test_rc=$pick_rc ;;
  esac
fi
echo "gate: tests exit $test_rc (log tmp/gate-test.log)"

if [ "$lint_rc" -eq 0 ] && [ "$test_rc" -eq 0 ]; then
  # the stamp lets the broker fast-forward this branch into main with no card (Polianka.Broker.AutoRun)
  if [ -z "$(git status --porcelain)" ]; then
    printf '{"commit": "%s", "result": "PASS", "at": "%s"}\n' "$(git rev-parse HEAD)" "$(date -u +%FT%TZ)" > "$ROOT/tmp/gate-stamp.json"
    echo "gate: PASS (stamp for $(git rev-parse --short HEAD))"
  else
    echo "gate: PASS, but the tree has uncommitted changes: commit, then run the gate again to stamp it"
  fi
  exit 0
fi
echo "gate: FAIL (lint $lint_rc, tests $test_rc)"
exit 1
