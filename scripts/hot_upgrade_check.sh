#!/usr/bin/env bash
# Hot-upgrade check: would the current tree load live into a node that runs a previous build?
# Builds PREV_REF (default: the commit before the newest change of test/state_shapes.snapshot) in a temp dir,
# starts its real supervision tree (MIX_ENV=test, core supervisor started by the harness) with topics holding state, loads the
# current tree's beams through scripts/hot_load.exs (the code path of scripts/hot-reload.sh) and checks that the
# load is accepted, every process survived and still answers, struct states match the new shape, and a topic
# still takes an append. Exit 0 = ok, 1 = a process died or hot_load would fall back to a restart.
# Usage: PREV_REF=<git ref> scripts/hot_upgrade_check.sh      (env KEEP_TMP=1 keeps the temp dir)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
export PATH="$ROOT/.pixi/envs/default/bin:$PATH" MIX_ENV=test
snap=$(git log -1 --format=%H -- test/state_shapes.snapshot 2>/dev/null || true)
PREV_REF=${PREV_REF:-${snap:+$snap^}}
[ -n "${PREV_REF:-}" ] || { echo "hot_upgrade_check: no PREV_REF and no state snapshot history" >&2; exit 2; }
PREV_SHA=$(git rev-parse --verify "$PREV_REF^{commit}")
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hot-upgrade-XXXXXX")
trap '[ -n "${KEEP_TMP:-}" ] || rm -rf "$TMP"' EXIT
echo "hot_upgrade_check: previous build $PREV_SHA, new tree $ROOT"

# the new tree's beams (the tree itself, as it is on disk now)
mix compile >/dev/null
NEW_EBIN=$(mix run --no-start -e 'IO.puts(Path.join(:code.lib_dir(:polianka), "ebin"))' 2>/dev/null | tail -1)
[ -d "$NEW_EBIN" ] || { echo "hot_upgrade_check: new ebin not found" >&2; exit 2; }

# the previous build: its tracked files, the same deps (symlinked) and the already compiled dep beams
git archive "$PREV_SHA" | tar -x -C "$TMP"
ln -s "$ROOT/deps" "$TMP/deps"
mkdir -p "$TMP/_build/test/lib"
for d in "$ROOT"/_build/test/lib/*; do
  [ "$(basename "$d")" = polianka ] || cp -R "$d" "$TMP/_build/test/lib/"
done
(cd "$TMP" && mix compile >/dev/null)

cd "$TMP"
HU_NEW_EBIN="$NEW_EBIN" HU_HOT_LOAD="$ROOT/scripts/hot_load.exs" \
  mix run "$ROOT/scripts/hot_upgrade_check.exs"
