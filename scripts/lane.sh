#!/usr/bin/env bash
# Lane worktrees for parallel workers.
#   scripts/lane.sh new <name>    worktree var/wt/<name> on branch lane-<name> (from main),
#                                 deps/.pixi linked, build dir var/build/<name>; prints the env to export
#   scripts/lane.sh env <name>    prints the env (eval "$(scripts/lane.sh env <name>)")
#   scripts/lane.sh done <name>   removes the worktree and its build dir; deletes the branch if merged
# Build dirs live under var/build/<name> (gitignored), never as _build_<lane> in the repo root.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cmd="${1:-}"; name="${2:-}"
[[ -n "$cmd" && -n "$name" && "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "usage: $0 new|env|done <name>" >&2; exit 2; }
wt="$ROOT/var/wt/$name"; build="$ROOT/var/build/$name"

env_lines() {
  cat <<EOF
cd "$wt"
export PATH="$ROOT/.pixi/envs/default/bin:\$PATH" MIX_HOME="$ROOT/var/mix" HEX_HOME="$ROOT/var/hex"
export MIX_BUILD_ROOT="$build" MIX_ENV=test
EOF
}

case "$cmd" in
  new)
    if [[ ! -d "$wt" ]]; then
      git -C "$ROOT" worktree add -q "$wt" -b "lane-$name" main 2>/dev/null || git -C "$ROOT" worktree add -q "$wt" "lane-$name"
    fi
    ln -sfn "$ROOT/deps" "$wt/deps"; ln -sfn "$ROOT/.pixi" "$wt/.pixi"
    mkdir -p "$build"
    env_lines ;;
  env) env_lines ;;
  done)
    [[ -d "$wt" ]] && git -C "$ROOT" worktree remove --force "$wt"
    rm -rf "$build" "$ROOT/_build_$name"
    if git -C "$ROOT" merge-base --is-ancestor "lane-$name" main 2>/dev/null; then git -C "$ROOT" branch -q -d "lane-$name" || true
    else echo "lane-$name not merged into main: branch kept" >&2; fi ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
