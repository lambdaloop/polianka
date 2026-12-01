#!/usr/bin/env python3
"""Regenerate scripts/test_timings.tsv from a traced full test run.

Usage (from the repo root):
  scripts/test_partitioned.sh 8 --trace --exclude known_failure
  python3 scripts/test_timings_from_trace.py tmp > scripts/test_timings.tsv

Reads tmp/test-part-*.log (ExUnit --trace output). A file's weight is the summed time of its
tests, in seconds. Test files with no timed test (excluded by tag) weigh 0.1 s.
"""
import glob
import os
import re
import sys

HDR = re.compile(r"^([\w.]+) \[(test/\S+?\.exs)\]\s*$")
TIMED = re.compile(r"^\s*\* test .*\(([\d.]+)ms\) \[L#\d+\]\s*$")


def main():
    d = sys.argv[1] if len(sys.argv) > 1 else "tmp"
    sums = {}
    for log in sorted(glob.glob(os.path.join(d, "test-part-*.log"))):
        cur = None
        with open(log, errors="replace") as fh:
            for line in fh:
                h = HDR.match(line.rstrip("\n"))
                if h:
                    cur = h.group(2)
                    continue
                t = TIMED.match(line)
                if t and cur:
                    sums[cur] = sums.get(cur, 0.0) + float(t.group(1)) / 1000
    print("# file<TAB>seconds: serial test time per file, summed from a traced full run (ExUnit --trace).")
    print("# Regenerate: scripts/test_partitioned.sh 8 --trace --exclude known_failure, then")
    print("#   python3 scripts/test_timings_from_trace.py tmp > scripts/test_timings.tsv")
    print("# scripts/test_partitioned.sh balances batches by these weights; unknown files weigh 3 s;")
    print("# files with no timed test weigh 0.1 s.")
    for f in sorted(glob.glob("test/**/*_test.exs", recursive=True)):
        print(f"{f}\t{max(sums.get(f, 0.0), 0.1):.1f}")


if __name__ == "__main__":
    main()
