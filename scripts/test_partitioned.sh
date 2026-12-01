#!/bin/bash
# Run the test files in N parallel BEAMs. Usage: scripts/test_partitioned.sh [N=8] [mix test args...]
# The files are cut into batches, longest first, weighted by scripts/test_timings.tsv (unknown files weigh
# 3 s). N workers take batches from one queue, so a batch that runs long does not leave the other workers
# idle. (A static split by these weights left one of 8 bins at 438 s while the others ran 98 to 231 s.)
# Each batch is one mix test BEAM. Output of batch NNNN goes to tmp/test-part-NNNN.log.
# TEST_FILE_LIST=<file> runs only the test files listed in it (scripts/land_check.sh uses this for affected tests).
# TEST_BATCH_S=<s> sets the batch weight (default: total weight / (3 N)).
# A file that weighs more than one batch is split into chunks of its tests (up to N), each its own batch, so a
# single heavy file does not hold the wall: chunk j runs the file with --exclude line:L for the tests of the
# other chunks. Only exclusions are added, so a test whose line was not found runs in every chunk rather than in
# none (an exclusion of a line where no test starts matches nothing). A chunk weighs at least TEST_CHUNK_S
# (default 15 s). The chunks of a file run at the same time in separate BEAMs, like separate files do, so a heavy
# file must not share fixed paths or names between its tests. TEST_SPLIT=0 turns the split off.
# TEST_SKIP_COMPILE=1: the caller compiled already (scripts/land_check.sh compiles once before the lint).
# The batches run mix test --no-compile: the tree is compiled once before them (here, or by the caller), and
# the no-op compile check costs every BEAM 10 to 12 s on a loaded node (deps and sources on NFS).
#
# Each batch is stopped after TEST_BIN_TIMEOUT seconds (default 900). A stopped batch is printed as
# "TIMED OUT" with the last lines of its log, instead of exiting silently.
#
# A batch whose BEAM died before its tests finished (no "Finished in" line, not a timeout) is rerun whole at
# once by its worker, beside the other batches; its first log is kept as tmp/test-part-NNNN.crash.log. Mix
# itself crashes in startup this way ("Application mix exited: shutdown"): mix test --no-compile reloads the
# consolidated protocols twice, and the second :code.purge kills mix's pubsub server when it is handling a
# compile broadcast from another BEAM on the same build directory (the lint) at that moment. A compile error
# or a crash in the code under test crashes the rerun too, and the run fails.
#
# One automatic retry at the end, and only for what failed:
#   - a test that failed in a batch is rerun alone, by its file:line from ExUnit's failure list;
#   - a batch that timed out is rerun whole, once (a hang does not name its failing test);
#   - a batch that finished with a failure but no test location (setup_all crash) is not retried and fails.
# A failure that repeats on the retry fails the run. TEST_RETRY=0 turns the retry off.
# Exit code is 0 only when every batch passes, or passes on its retry.
set -u
cd "$(dirname "$0")/.."
N=${1:-8}; shift || true
MIXARGS=("$@")
export MIX_ENV=test
# Run without the pixi env on PATH (e.g. from a bare shell): use the env's own mix.
if ! command -v mix >/dev/null 2>&1 && [ -x .pixi/envs/default/bin/mix ]; then
  export PATH="$PWD/.pixi/envs/default/bin:$PATH"
fi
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
[ "${TEST_SKIP_COMPILE:-0}" = 1 ] || mix compile >/dev/null || exit 1
mkdir -p tmp
rm -rf tmp/batches tmp/claimed tmp/results tmp/chunkargs tmp/test-part-*.log tmp/test-retry.log
mkdir -p tmp/batches tmp/claimed tmp/results tmp/chunkargs
if [ -n "${TEST_FILE_LIST:-}" ]; then
  # Chosen by scripts/affected_tests.py: run only these files.
  sort "$TEST_FILE_LIST" > tmp/test-files.txt
else
  find test -name '*_test.exs' | sort > tmp/test-files.txt
fi
nfiles=$(wc -l < tmp/test-files.txt | tr -d ' ')
if [ "$nfiles" = 0 ]; then echo "no test files to run"; echo "wall 0 s"; exit 0; fi
awk -v n="$N" -v tgt="${TEST_BATCH_S:-0}" -v splitting="${TEST_SPLIT:-1}" -v minchunk="${TEST_CHUNK_S:-15}" '
  # the lines where the tests of a file start, into tl[1..m]
  function testlines(file,   line, ln, m) {
    m = 0; ln = 0
    while ((getline line < file) > 0) { ln++; if (line ~ /^[ \t]*(test|property)[ (]/) tl[++m] = ln }
    close(file)
    return m
  }
  function emit(files, args,   fn) {
    b++; fn = sprintf("tmp/batches/%04d.txt", b); printf "%s\n", files > fn; close(fn)
    if (args != "") { fn = sprintf("tmp/chunkargs/%04d.args", b); printf "%s\n", args > fn; close(fn) }
  }
  FNR == NR { if ($0 !~ /^#/ && NF >= 2) w[$1] = $2; next }
  { f[++c] = $0 }
  END {
    for (i = 1; i <= c; i++) { wt[i] = (f[i] in w) ? w[f[i]] : 3; idx[i] = i; total += wt[i] }
    for (i = 2; i <= c; i++) {
      k = idx[i]; j = i - 1
      while (j >= 1 && wt[idx[j]] < wt[k]) { idx[j + 1] = idx[j]; j-- }
      idx[j + 1] = k
    }
    if (tgt <= 0) tgt = total / (n * 3)
    b = 0; acc = 0; cur = ""
    for (i = 1; i <= c; i++) {
      k = idx[i]
      if (splitting == 1 && wt[k] > tgt && n > 1) {
        # chunks: as many as batches it weighs (each at least minchunk s, a BEAM boot is not free), at most N
        # and at most its tests; the tests go round-robin
        cs = (tgt > minchunk) ? tgt : minchunk
        kk = int(wt[k] / cs); if (kk * cs < wt[k]) kk++
        if (kk > n) kk = n
        m = testlines(f[k])
        if (kk > m) kk = m
        if (kk > 1) {
          if (cur != "") { emit(cur, ""); cur = ""; acc = 0 }
          for (j = 1; j <= kk; j++) {
            args = ""
            for (t = 1; t <= m; t++) if ((t - 1) % kk + 1 != j) args = args " --exclude line:" tl[t]
            emit(f[k], substr(args, 2))
          }
          printf "split %s (%.0f s, %d tests) into %d chunks\n", f[k], wt[k], m, kk > "/dev/stderr"
          continue
        }
      }
      if (cur != "" && acc + wt[k] > tgt) { emit(cur, ""); cur = ""; acc = 0 }
      cur = (cur == "") ? f[k] : cur " " f[k]; acc += wt[k]
    }
    if (cur != "") emit(cur, "")
    printf "batches: %d, estimated %.0f s in total, target %.0f s per batch\n", b, total, tgt > "/dev/stderr"
  }' scripts/test_timings.tsv tmp/test-files.txt 2>tmp/test-bins-estimate.txt
cat tmp/test-bins-estimate.txt
# Never more workers than batches: an idle worker would start a BEAM with nothing to run.
nbatches=$(ls tmp/batches | wc -l | tr -d ' ')
[ "$N" -gt "$nbatches" ] && N=$nbatches
# Each BEAM starts one scheduler per core by default, so N BEAMs oversubscribe the machine (N x cores
# threads) and timing-sensitive tests flake under load. Give each BEAM its share of the cores.
per=$(( $(nproc) / N ))
[ "$per" -lt 2 ] && per=2

timed_out() { [ "$1" = 124 ] || [ "$1" = 137 ]; }
# file:line of each failing test in an ExUnit log (the location line under each failure header)
failing_locs() { grep -hoE '^ +test/[^ ]+_test\.exs:[0-9]+$' "$1" 2>/dev/null | tr -d ' ' | sort -u; }

# One worker: takes the next batch by renaming it out of tmp/batches (a rename is atomic, so one worker
# wins each batch), runs it in one BEAM and stores its exit status in tmp/results/NNNN.rc. A batch that
# crashed before its tests finished is run once more at once (its first exit status in NNNN.crashed).
work() {
  local b name chunk brc
  for b in tmp/batches/*.txt; do
    [ -e "$b" ] || continue
    name=$(basename "$b" .txt)
    mv "$b" "tmp/claimed/$name.txt" 2>/dev/null || continue
    chunk=(); [ -s "tmp/chunkargs/$name.args" ] && read -r -a chunk <"tmp/chunkargs/$name.args"
    run_batch "$name"; brc=$?
    if [ "$brc" != 0 ] && ! timed_out "$brc" && [ "$RETRY" = 1 ] && ! grep -q '^Finished in' "tmp/test-part-$name.log"; then
      mv "tmp/test-part-$name.log" "tmp/test-part-$name.crash.log"
      echo "$brc" >"tmp/results/$name.crashed"
      run_batch "$name"; brc=$?
    fi
    echo "$brc" >"tmp/results/$name.rc"
  done
}
run_batch() {
  ERL_FLAGS="${ERL_FLAGS:-} +S $per:$per" timeout -k 10 "$TIMEOUT" mix test --no-compile $(cat "tmp/claimed/$1.txt") ${chunk[@]+"${chunk[@]}"} ${MIXARGS[@]+"${MIXARGS[@]}"} >"tmp/test-part-$1.log" 2>&1
}
pids=()
for w in $(seq 1 "$N"); do work & pids+=($!); done
for p in "${pids[@]}"; do wait "$p"; done

rc=0
if [ -n "$(ls tmp/batches 2>/dev/null)" ]; then echo "FAILED: batches were not run: $(ls tmp/batches)"; rc=1; fi
retry_args=()
for rf in tmp/results/*.rc; do
  name=$(basename "$rf" .rc)
  rci=$(cat "$rf")
  log="tmp/test-part-$name.log"
  crashed=""
  if [ -e "tmp/results/$name.crashed" ]; then
    crashed=1
    echo "CRASHED: batch $name exited $(cat "tmp/results/$name.crashed") before its tests finished and was rerun at once (exit $rci). Log: tmp/test-part-$name.crash.log. Last lines:"
    tail -n 5 "tmp/test-part-$name.crash.log"
  fi
  [ "$rci" = 0 ] && continue
  if timed_out "$rci"; then
    echo "TIMED OUT: batch $name ran past ${TIMEOUT} s and was stopped. Log: $log. Last lines:"
    tail -n 5 "$log"
    retry_args+=($(cat "tmp/claimed/$name.txt"))
  else
    locs=$(failing_locs "$log")
    if [ -n "$locs" ]; then
      retry_args+=($locs)
    elif [ -n "$crashed" ] && ! grep -q '^Finished in' "$log"; then
      echo "FAILED: batch $name crashed again on its rerun (exit $rci). Log: $log. Last lines:"
      tail -n 5 "$log"
      rc=1
    elif ! grep -q '^Finished in' "$log"; then
      echo "CRASHED: batch $name exited $rci before its tests finished. Log: $log. Last lines:"
      tail -n 5 "$log"
      retry_args+=($(cat "tmp/claimed/$name.txt"))
    else
      echo "FAILED: batch $name exited $rci with no failing test location. Log: $log"
      rc=1
    fi
  fi
done

if [ "${#retry_args[@]}" -gt 0 ] && [ "$rc" = 0 ]; then
  if [ "$RETRY" != 1 ]; then
    echo "FAILED: ${#retry_args[@]} test location(s) failed; retry is off (TEST_RETRY=0)"
    rc=1
  else
    # the chunks of one file that all timed out or crashed name the file once each
    mapfile -t retry_args < <(printf '%s\n' "${retry_args[@]}" | sort -u)
    echo "RETRY: rerunning ${#retry_args[@]} failed test location(s) or timed-out or crashed batch file(s) once"
    ERL_FLAGS="${ERL_FLAGS:-} +S $(nproc):$(nproc)" timeout -k 10 "$TIMEOUT" mix test --no-compile "${retry_args[@]}" ${MIXARGS[@]+"${MIXARGS[@]}"} >tmp/test-retry.log 2>&1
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
