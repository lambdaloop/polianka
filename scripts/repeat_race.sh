#!/usr/bin/env bash
# Race hunting: run the race-prone suites many times and stop at the first failure.
# Not part of ci.sh (slow). Usage: scripts/repeat_race.sh [N] [extra mix test args]
# Default N is 20 repeats of the topic, session and watches suites.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test
N="${1:-20}"
[ $# -gt 0 ] && shift
SUITES="${RACE_SUITES:-test/topic test/session test/watches}"
echo "== mix test --repeat-until-failure $N $SUITES"
# shellcheck disable=SC2086
mix test --repeat-until-failure "$N" --exclude known_failure "$@" $SUITES
