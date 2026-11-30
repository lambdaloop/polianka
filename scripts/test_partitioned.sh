#!/bin/bash
# Run the full suite in N parallel BEAMs. Usage: scripts/test_partitioned.sh [N=8] [mix test args...]
# Each BEAM gets a list of whole test files. Files are assigned longest-first to the least-loaded
# bin (LPT), weighted by scripts/test_timings.tsv (unknown files weigh 3 s), so the bins finish together.
# Output of bin i goes to tmp/test-part-i.log.
# TEST_FILE_LIST=<file> runs only the test files listed in it (scripts/land_check.sh uses this for affected tests).
#
# Each bin is stopped after TEST_BIN_TIMEOUT seconds (default 900). A stopped bin is printed as
# "TIMED OUT" with the last lines of its log, instead of exiting silently.
#
# One automatic retry, and only for what failed:
#   - a test that failed in a bin is rerun alone, by its file:line from ExUnit's failure list;
#   - a bin that timed out is rerun whole, once (a hang does not name its failing test);
#   - a failure with no test location (compile error, setup crash) is not retried and fails the run.
# A failure that repeats on the retry fails the run. TEST_RETRY=0 turns the retry off.
# Exit code is 0 only when every bin passes, or passes on its retry.
set -u
cd "$(dirname "$0")/.."
N=${1:-8}; shift || true
MIXARGS=("$@")
export MIX_ENV=test
# git from the pixi env lives on NFS: each exec loads it and its libraries over the network, 60 ms idle and
# seconds under 8 BEAMs (worktree_land_test.exs: 564 s with it, 22 s with /usr/bin/git). Tests run git
# thousands of times, so a local git goes first on PATH. Set here, before the BEAMs boot: the hub reads
# PATH once at start.
if [ -x /usr/bin/git ] && [ "$(command -v git)" != /usr/bin/git ]; then
  fastbin="${TMPDIR:-/tmp}/polianka-test-bin"
  mkdir -p "$fastbin" && ln -sf /usr/bin/git "$fastbin/git" && export PATH="$fastbin:$PATH"
fi
TIMEOUT=${TEST_BIN_TIMEOUT:-900}
RETRY=${TEST_RETRY:-1}
start=$(date +%s)
mix compile >/dev/null || exit 1
mkdir -p tmp
rm -f tmp/test-part-*.log tmp/test-bin-*.txt tmp/test-retry.log
if [ -n "${TEST_FILE_LIST:-}" ]; then
  # Chosen by scripts/affected_tests.py: run only these files.
  sort "$TEST_FILE_LIST" > tmp/test-files.txt
else
  find test -name '*_test.exs' | sort > tmp/test-files.txt
fi
nfiles=$(wc -l < tmp/test-files.txt | tr -d ' ')
if [ "$nfiles" = 0 ]; then echo "no test files to run"; echo "wall 0 s"; exit 0; fi
# Never more bins than files: an empty bin would start a BEAM with nothing to run.
[ "$N" -gt "$nfiles" ] && N=$nfiles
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
ls tmp/test-bin-*.txt >/dev/null 2>&1 || { echo "FAILED: no test bins were built (see tmp/test-bins-estimate.txt)"; exit 1; }
# Each BEAM starts one scheduler per core by default, so N BEAMs oversubscribe the machine (N x cores
# threads) and timing-sensitive tests flake under load. Give each BEAM its share of the cores.
per=$(( $(nproc) / N ))
[ "$per" -lt 2 ] && per=2

# Runs one BEAM per bin and stores each exit status in rcs[i]. 124 (timeout) and 137 (timeout -k) mean stopped.
declare -a rcs=()
run_bins() {
  local pids=() ids=() i k
  for i in $(seq 1 "$N"); do
    [ -f "tmp/test-bin-$i.txt" ] || continue
    ERL_FLAGS="${ERL_FLAGS:-} +S $per:$per" timeout -k 10 "$TIMEOUT" mix test $(cat "tmp/test-bin-$i.txt") ${MIXARGS[@]+"${MIXARGS[@]}"} >"tmp/test-part-$i.log" 2>&1 &
    pids+=($!); ids+=("$i")
  done
  for k in "${!pids[@]}"; do
    wait "${pids[$k]}"
    rcs[${ids[$k]}]=$?
  done
}
timed_out() { [ "$1" = 124 ] || [ "$1" = 137 ]; }
# file:line of each failing test in an ExUnit log (the location line under each failure header)
failing_locs() { grep -hoE '^ +test/[^ ]+_test\.exs:[0-9]+$' "$1" 2>/dev/null | tr -d ' ' | sort -u; }

rc=0
run_bins
retry_args=()
for i in "${!rcs[@]}"; do
  rci=${rcs[$i]}
  [ "$rci" = 0 ] && continue
  if timed_out "$rci"; then
    echo "TIMED OUT: partition $i ran past ${TIMEOUT} s and was stopped. Log: tmp/test-part-$i.log. Last lines:"
    tail -n 5 "tmp/test-part-$i.log"
    retry_args+=($(cat "tmp/test-bin-$i.txt"))
  else
    locs=$(failing_locs "tmp/test-part-$i.log")
    if [ -n "$locs" ]; then
      retry_args+=($locs)
    else
      echo "FAILED: partition $i exited $rci with no failing test location. Log: tmp/test-part-$i.log"
      rc=1
    fi
  fi
done

if [ "${#retry_args[@]}" -gt 0 ] && [ "$rc" = 0 ]; then
  if [ "$RETRY" != 1 ]; then
    echo "FAILED: ${#retry_args[@]} test location(s) failed; retry is off (TEST_RETRY=0)"
    rc=1
  else
    echo "RETRY: rerunning ${#retry_args[@]} failed test location(s) or timed-out partition file(s) once"
    ERL_FLAGS="${ERL_FLAGS:-} +S $(nproc):$(nproc)" timeout -k 10 "$TIMEOUT" mix test "${retry_args[@]}" ${MIXARGS[@]+"${MIXARGS[@]}"} >tmp/test-retry.log 2>&1
    rrc=$?
    grep -h "^Finished in\|tests,.*failure" tmp/test-retry.log
    if [ "$rrc" = 0 ]; then
      echo "RETRY PASSED: the failures did not repeat (load-sensitive, not a regression)"
    else
      rc=1
      if timed_out "$rrc"; then
        echo "FAILED: the retry timed out again after ${TIMEOUT} s. Log: tmp/test-retry.log"
      else
        echo "FAILED: the failures repeated on retry. Log: tmp/test-retry.log"
      fi
    fi
  fi
fi

grep -h "^Result:\|^Finished in" tmp/test-part-*.log
echo "wall $(( $(date +%s) - start )) s"
if [ "$rc" != 0 ]; then echo "FAILED: see tmp/test-part-*.log"; fi
exit $rc
