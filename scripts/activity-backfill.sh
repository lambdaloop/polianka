#!/usr/bin/env bash
# activity-backfill.sh : the hub action `activity-backfill-run`.
# Back-fills past Activity visits from the store, old hub and pi sessions. Idempotent: re-runs add nothing new.
# Runs PoliankaWeb.Visits.Backfill.run/0 in the current polianka-elixir release and prints its result.
set -euo pipefail
BIN=/groups/karashchuk/home/karashchukl/projects/pi/polianka-elixir/var/releases/current/bin/polianka
exec "$BIN" rpc 'IO.inspect(PoliankaWeb.Visits.Backfill.run(), limit: :infinity)'
