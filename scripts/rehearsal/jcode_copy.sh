#!/usr/bin/env bash
# Rehearsal setup for a COPY of the real jcode topic (docs/rehearsal-jcode.md).
#
#   scripts/rehearsal/jcode_copy.sh [--stamp S] [--src DIR] [--seed-db DB] [--base DIR] [--src-topic T]
#
# Never contacts the node: it copies files, exports the seed history and PRINTS the rpc
# commands (launch the TS root, seed, switch). The lead runs those, then checks.py.
# Copies .pi/hub.json (actions replaced by echo dry runs) and dev/ (specs, ledger,
# topic notes) WITHOUT worktrees, runtime state or the source topic's session registry.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MAIN=${ROOT%%/var/wt/*}
STAMP=$(date -u +%m%d%H%M%S)
SRC=/groups/karashchuk/home/karashchukl/projects/pi/jcode
SEED_DB=$MAIN/var/l1a_import/core.db
SRC_TOPIC=t_01M7XDFDD2KVA2AVE6Y65G7JGF
SRC_DIR=jcode
BASE=$MAIN/var/rehearsal/jcode-copy
TS=${POLIANKA_TS:-/groups/karashchuk/home/karashchukl/projects/pi/polianka}
while [ $# -gt 0 ]; do
  case "$1" in
    --stamp) STAMP=$2; shift 2 ;;
    --src) SRC=$2; shift 2 ;;
    --seed-db) SEED_DB=$2; shift 2 ;;
    --src-topic) SRC_TOPIC=$2; shift 2 ;;
    --src-dir) SRC_DIR=$2; shift 2 ;;
    --base) BASE=$2; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
case "$SEED_DB" in */var/trial-*) echo "refusing a trial database: $SEED_DB" >&2; exit 2 ;; esac
SLUG=rh-jcode-$STAMP
DIR=$BASE/$STAMP
PROJ=$DIR/proj
[ -e "$DIR" ] && { echo "$DIR exists; pick another --stamp" >&2; exit 2; }
mkdir -p "$PROJ"

# 1. files: .pi/hub.json and dev/ (no worktrees, no runtime state, no big blobs)
mkdir -p "$PROJ/.pi"
# dev/ is large (sessions, reports, results, worktrees, builds): take only specs, guards
# and the topic's ledger/notes.
mkdir -p "$PROJ/dev/topics/$SLUG"
for d in specs guards; do
  [ -d "$SRC/dev/$d" ] && rsync -a --max-size=5m "$SRC/dev/$d/" "$PROJ/dev/$d/" || true
done
T=$SRC/dev/topics/$SRC_DIR
for f in ledger.jsonl ledger.state.json intent.jsonl asks.jsonl proposals.json; do
  [ -f "$T/$f" ] && cp "$T/$f" "$PROJ/dev/topics/$SLUG/" || true
done
[ -d "$T/notes" ] && rsync -a --max-size=5m "$T/notes/" "$PROJ/dev/topics/$SLUG/notes/" || true
du -sh "$PROJ/dev"
python3 - "$SRC/.pi/hub.json" "$PROJ/.pi/hub.json" <<'PY'
import json, sys
src = json.load(open(sys.argv[1]))
echo = lambda run, summary: {"description": "Rehearsal dry run (echo only)", "summary": summary, "run": run,
                             "approve": "auto", "modes": ["build", "manager"], "restart_hosts": "none",
                             "restart_root": False, "timeout_s": 30, "cwd": "."}
out = {k: src[k] for k in ("hub_url", "host_alias") if k in src}
# every real action becomes an echo: the copy can never deploy anything
out["actions"] = {
    "deploy": {**echo("echo rehearsal-deploy-dry-run {sha}", "deploy (dry run) {sha}"),
               "args": {"sha": {"pattern": "[0-9a-f]{7,40}", "description": "any sha, echoed only"}}},
    "echo-check": echo("echo rehearsal-action-ok", "echo check"),
}
json.dump(out, open(sys.argv[2], "w"), indent=2)
PY
printf '# jcode topic copy for rehearsal %s\n' "$STAMP" > "$PROJ/README.md"
git -C "$PROJ" init -q
git -C "$PROJ" add README.md .pi/hub.json
git -C "$PROJ" commit -qm "rehearsal copy $STAMP"

# 2. seed history (read-only seed db)
python3 "$HERE/seed_export.py" "$SEED_DB" "$SRC_TOPIC" "$DIR/seed.jsonl" --stamp "$STAMP"

NODE=$(command -v node || echo node)
cat > "$DIR/env.sh" <<EOF
export RH_STAMP=$STAMP RH_SLUG=$SLUG RH_DIR=$DIR RH_PROJ=$PROJ RH_SEED=$DIR/seed.jsonl
EOF
q() { printf '%s' "$1" | sed 's/"/\\"/g'; }
LAUNCH="System.cmd(\"setsid\", [\"-f\", \"sh\", \"-c\", \"cd $(q "$PROJ") && exec $NODE $TS/ext/bin/polianka-jcode.mjs $SLUG --headless >> $DIR/launcher.log 2>&1 < /dev/null\"]) |> IO.inspect()"
SEED="Code.eval_string(File.read!(\"$HERE/seed.exs\"), seed: \"$DIR/seed.jsonl\", folder: \"$PROJ\", slug: \"$SLUG\")"
cat > "$DIR/commands.txt" <<EOF
# rehearsal $STAMP  (slug $SLUG, folder $PROJ)
# rpc helper: $HERE/rpc.sh 'EXPR'
# 1. launch the TS root (setsid, outside any agent sandbox):
$HERE/rpc.sh '$LAUNCH'
# 2. wait for the root, then seed the history:
$HERE/rpc.sh '$SEED'
# 3. run the checklist (it switches to Elixir and back itself):
python3 $HERE/checks.py --live --dir $DIR
# manual switches if needed:
$HERE/rpc.sh 'IO.inspect(Polianka.Adopt.to_elixir("$PROJ", "$SLUG"))'
$HERE/rpc.sh 'IO.inspect(Polianka.Adopt.to_ts("$PROJ", "$SLUG"))'
EOF
cat "$DIR/commands.txt"
echo "dry run without the node: python3 $HERE/checks.py --dry-run --dir $DIR"
