#!/bin/bash
# Run the test suite in N parallel BEAMs (mix test --partitions). Usage: scripts/test_partitioned.sh [N=8] [mix test args...]
# Exit code is 0 only when every partition passes. Output of partition i goes to tmp/test-part-i.log.
set -u
cd "$(dirname "$0")/.."
N=${1:-8}; shift || true
export MIX_ENV=test
mix compile >/dev/null || exit 1
mkdir -p tmp
pids=()
for i in $(seq 1 "$N"); do
  MIX_TEST_PARTITION=$i mix test --partitions "$N" "$@" >"tmp/test-part-$i.log" 2>&1 &
  pids+=($!)
done
rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
grep -h "^Result:\|^Finished in" tmp/test-part-*.log
if [ "$rc" != 0 ]; then echo "FAILED: see tmp/test-part-*.log"; fi
exit $rc
