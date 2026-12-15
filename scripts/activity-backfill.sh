#!/usr/bin/env bash
# activity-backfill.sh : the hub action `activity-backfill-run`.
# Back-fills past Activity visits from the store, old hub and pi sessions. Idempotent: re-runs add nothing new.
# Runs PoliankaWeb.Visits.Backfill.run/0 in the current polianka-elixir release and prints its result. The old TS hub's
# hub.db is read from POLIANKA_HUB_DB in the release's environment (skipped when unset).
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
BIN="${POLIANKA_RELEASE:-$ROOT/var/releases/current/bin/polianka}"
exec "$BIN" rpc 'IO.inspect(PoliankaWeb.Visits.Backfill.run(), limit: :infinity)'
