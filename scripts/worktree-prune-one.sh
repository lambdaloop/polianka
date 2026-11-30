#!/usr/bin/env bash
# worktree-prune-one.sh NAME [dry|apply] : one-tree trial of the worktree prune in the running polianka-elixir node.
# Looks only at the tree named NAME (its branch's last segment). dry (default) deletes nothing. apply deletes that one
# tree in place if it still passes every check and keeps its branch. The plan TSV is written before the delete (the
# manifest) and again with the outcome. The node runs the delete in the background: this script waits at most 90 s
# for it and prints the outcome, or "still running" with the plan path, which then gets the outcome when the run ends.
set -euo pipefail
NAME=${1:-}
MODE=${2:-dry}
case "$NAME" in ""|*[!A-Za-z0-9._-]*) echo "usage: worktree-prune-one.sh NAME [dry|apply]" >&2; exit 2 ;; esac
case "$MODE" in dry|apply) ;; *) echo "usage: worktree-prune-one.sh NAME [dry|apply]" >&2; exit 2 ;; esac
APPLY=false
[ "$MODE" = apply ] && APPLY=true
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
case "$ROOT" in */var/wt/*) ROOT=${ROOT%%/var/wt/*} ;; esac
EXPR=$(cat <<EOF
try do
  repos = Polianka.Worktrees.Prune.periodic_repos()
  started = System.monotonic_time(:millisecond)
  case Polianka.Worktrees.Prune.run_bounded([repos: repos, apply: $APPLY, root: "$ROOT/var", only: ["$NAME"]], 90_000) do
    {:running, plan} ->
      IO.puts("worktree prune one: name=$NAME mode=$MODE status=still running in the node, plan=#{plan || "not written yet"}")
    {:done, r} ->
      secs = Float.round((System.monotonic_time(:millisecond) - started) / 1000, 1)
      IO.puts("worktree prune one: name=$NAME mode=$MODE status=done rows=#{length(r.rows)} removed=#{r.removed} elapsed=#{secs}s plan=#{r.plan}")
      for row <- r.rows do
        IO.puts(Enum.join([row.repo, row.name, row.branch, row.path, Atom.to_string(row.verdict), row.action, row.reason], " | "))
      end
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
