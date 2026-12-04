#!/usr/bin/env bash
# migrate-rehearsal.sh prepare|run|status: the migration window on COPIES of the live data (architecture B7).
#   prepare  DIR CORE_SNAPSHOT RUNTIME_SNAPSHOT [LIVE_BLOBS]
#            copy the two snapshots (taken inside the live node: `mix polianka.snapshot`, Live.runtime_snapshot) into
#            DIR as core.copy.db and runtime.copy.db and hardlink the blobs (same filesystem) to DIR/blobs.
#   run      DIR OUT   start the rehearsal test DETACHED (mix test --only real_copy); OUT gets table.md, the journal
#            and a `done` marker when it ends. Optional env: REHEARSAL_RELEASE + REHEARSAL_NODE_BIN (real smoke boots),
#            REHEARSAL_CASES (e.g. 1,2), REHEARSAL_FIXTURE=1 (small built-in copy).
#   status   OUT       the table so far.
# It refuses any path under the live data dir ($POLIANKA_DATA) and writes only under DIR and OUT.
set -euo pipefail
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
LIVE="${POLIANKA_DATA:-/nvme1/${USER:-$(id -un)}/polianka-data}"

die() { echo "migrate-rehearsal: $1" >&2; exit "${2:-1}"; }
not_live() {
  local p
  p="$(readlink -m "$1")"
  [[ "$p" != "$LIVE" && "$p" != "$LIVE"/* ]] || die "$1 is under the live data dir $LIVE: copies only" 2
}

cmd="${1:-}"
shift || true
case "$cmd" in
  prepare)
    dir="${1:?DIR}" core="${2:?CORE_SNAPSHOT}" rt="${3:?RUNTIME_SNAPSHOT}" blobs="${4:-}"
    not_live "$dir"; not_live "$core"; not_live "$rt"
    mkdir -p "$dir"
    need=$(( $(stat -c %s "$core") * 4 ))
    free=$(df -PB1 "$dir" | awk 'NR==2 {print $4}')
    (( free > need )) || die "not enough disk in $dir: need $need bytes, have $free" 1
    cp --reflink=auto "$core" "$dir/core.copy.db"
    cp --reflink=auto "$rt" "$dir/runtime.copy.db"
    # blobs are only read by the rehearsal and never rewritten in place: a hardlink copy costs no space or time (it
    # does add a link to each live blob file; pass nothing to rehearse without blobs)
    if [[ -n "$blobs" ]]; then cp -al "$blobs" "$dir/blobs"; else mkdir -p "$dir/blobs"; fi
    echo "prepared $dir ($(du -sh "$dir" | cut -f1) apart from the hardlinked blobs)"
    ;;
  run)
    dir="${1:?DIR}" out="${2:?OUT}"
    not_live "$dir"; not_live "$out"
    mkdir -p "$out"
    rm -f "$out/done"
    cd "$here"
    [[ -d "$here/.pixi/envs/default/bin" ]] && export PATH="$here/.pixi/envs/default/bin:$PATH"
    # a detached BEAM: the 10 minute limit of the caller does not apply; the log and the table are in OUT
    REHEARSAL_DIR="$dir" REHEARSAL_OUT="$out" setsid nohup bash -c \
      'mix test --only real_copy test/migrate/rehearsal_test.exs; echo "exit=$?" > "$REHEARSAL_OUT/exit"' \
      >"$out/run.log" 2>&1 </dev/null &
    echo "started: tail $out/run.log, table in $out/table.md, done marker $out/done"
    ;;
  status)
    out="${1:?OUT}"
    [[ -f "$out/table.md" ]] && cat "$out/table.md" || echo "no table yet"
    [[ -f "$out/done" ]] && echo "done: $(cat "$out/done")" || echo "still running (or not started)"
    [[ -f "$out/exit" ]] && cat "$out/exit" || true
    ;;
  *) die "usage: migrate-rehearsal.sh prepare|run|status ..." 2 ;;
esac
