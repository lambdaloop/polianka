#!/usr/bin/env bash
# worktree-prune-dry-run.sh : the hub action `worktree-prune-dry-run`, read-only.
# Runs Polianka.Worktrees.Prune.run with apply: false in the running polianka-elixir node: one line per tree it
# would delete in place (name, branch, path, idle days, owner), a summary line with the kept count and the plan
# TSV path (var/log/worktree-prune/<stamp>.tsv, one row per checked tree with its keep reason). Never deletes.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
case "$ROOT" in */var/wt/*) ROOT=${ROOT%%/var/wt/*} ;; esac
EXPR=$(cat <<EOF
try do
  repos = Polianka.Tools.Worktree.Trees.known_repos(%{cwd: "$ROOT"})
  started = System.monotonic_time(:millisecond)
  r = Polianka.Worktrees.Prune.run(repos: repos, apply: false, root: "$ROOT/var", budget_ms: 40_000)
  secs = Float.round((System.monotonic_time(:millisecond) - started) / 1000, 1)
  prune = Enum.filter(r.rows, &(&1.verdict == :prune))
  IO.puts("worktree prune dry run: repos=#{length(repos)} checked=#{length(r.rows)} to_prune=#{length(prune)} kept=#{length(r.rows) - length(prune)} removed=#{r.removed} elapsed=#{secs}s plan=#{r.plan}")
  for row <- prune do
    IO.puts(Enum.join([row.repo, row.name, row.branch, row.path, "idle #{row.idle_days} d", row.owner || "-"], " | "))
  end
rescue
  e -> IO.puts("ERROR: " <> Exception.message(e))
end
:ok
EOF
)
OUT=$(bash "$HERE/rehearsal/rpc.sh" "$EXPR")
echo "$OUT"
case "$OUT" in *"ERROR: "*) exit 1 ;; esac
