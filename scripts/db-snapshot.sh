#!/usr/bin/env bash
# Consistent copy of the live core.db, taken by the running node (online VACUUM INTO
# beside the writer, fsync, quick_check, atomic rename). Never open a live core.db
# with sqlite3 or any outside reader: it can block the hub's writer.
#
#   scripts/db-snapshot.sh [DEST]     default DEST: var/snapshots/core-<utc>.db
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${POLIANKA_BIN:-$ROOT/var/releases/current/bin/polianka}"
DEST="${1:-$ROOT/var/snapshots/core-$(date -u +%Y%m%dT%H%M%SZ).db}"
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac
[ -e "$DEST" ] && { echo "db-snapshot: $DEST exists" >&2; exit 1; }
mkdir -p "$(dirname "$DEST")"

# The path travels as base64 so no quoting can break the rpc expression.
B64="$(printf '%s' "$DEST" | base64 -w0)"
exec "$BIN" rpc "
dest = Base.decode64!(\"$B64\")
case Polianka.EventStore.snapshot(Polianka.EventStore, dest, 600_000) do
  {:ok, info} -> IO.puts(JSON.encode!(info))
  {:error, e} -> IO.puts(:stderr, \"db-snapshot failed: #{inspect(e)}\"); System.halt(1)
end
"
