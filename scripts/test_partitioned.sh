#!/bin/bash
# Run the full suite in N parallel BEAMs. Usage: scripts/test_partitioned.sh [N=8] [mix test args...]
# Each BEAM gets a list of whole test files. Files are assigned longest-first to the least-loaded
# bin (LPT), weighted by scripts/test_timings.tsv (unknown files weigh 3 s), so the bins finish together.
# Exit code is 0 only when every bin passes. Output of bin i goes to tmp/test-part-i.log.
# Each bin is killed after TEST_BIN_TIMEOUT seconds (default 900), so a hung BEAM fails the run instead of blocking it.
# 400 was too short on a loaded box: bins ran 225-400+ s and were killed before reporting.
set -u
cd "$(dirname "$0")/.."
N=${1:-8}; shift || true
export MIX_ENV=test
start=$(date +%s)
mix compile >/dev/null || exit 1
mkdir -p tmp
rm -f tmp/test-part-*.log tmp/test-bin-*.txt
find test -name '*_test.exs' | sort > tmp/test-files.txt
awk -v n="$N" '
  FNR == NR { if ($0 !~ /^#/ && NF >= 2) w[$1] = $2; next }
  { f[++c] = $0 }
  END {
    for (i = 1; i <= c; i++) { wt[i] = (f[i] in w) ? w[f[i]] : 3; idx[i] = i }
    for (i = 2; i <= c; i++) {
      k = idx[i]; j = i - 1
      while (j >= 1 && wt[idx[j]] < wt[k]) { idx[j + 1] = idx[j]; j-- }
      idx[j + 1] = k
    }
    for (b = 1; b <= n; b++) load[b] = 0
    for (i = 1; i <= c; i++) {
      k = idx[i]; best = 1
      for (b = 2; b <= n; b++) if (load[b] < load[best]) best = b
      load[best] += wt[k]
      print f[k] >> ("tmp/test-bin-" best ".txt")
    }
    for (b = 1; b <= n; b++) printf "bin %d: %.0f s estimated\n", b, load[b] > "/dev/stderr"
  }' scripts/test_timings.tsv tmp/test-files.txt 2>tmp/test-bins-estimate.txt
cat tmp/test-bins-estimate.txt
# Each BEAM starts one scheduler per core by default, so N BEAMs oversubscribe the machine (N x cores
# threads) and timing-sensitive tests flake under load. Give each BEAM its share of the cores.
per=$(( $(nproc) / N ))
[ "$per" -lt 2 ] && per=2
pids=()
for i in $(seq 1 "$N"); do
  [ -f "tmp/test-bin-$i.txt" ] || continue
  ERL_FLAGS="${ERL_FLAGS:-} +S $per:$per" timeout -k 10 "${TEST_BIN_TIMEOUT:-900}" mix test $(cat "tmp/test-bin-$i.txt") "$@" >"tmp/test-part-$i.log" 2>&1 &
  pids+=($!)
done
rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
grep -h "^Result:\|^Finished in" tmp/test-part-*.log
echo "wall $(( $(date +%s) - start )) s"
if [ "$rc" != 0 ]; then echo "FAILED: see tmp/test-part-*.log"; fi
exit $rc
