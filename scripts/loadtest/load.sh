#!/usr/bin/env bash
# Load generators for the load harness (test runs only). Each process is bounded by `timeout -s KILL`,
# so nothing outlives its window even if the caller dies.
#
# usage: load.sh <cpu|io|procs> <count> <seconds> [tree]   (tree: default this repo)
#   cpu    busy python loops (pure CPU hogs)
#   io     git --no-optional-locks status loops on a large tree (NFS metadata and reads)
#   procs  rapid short processes (fork and exec churn)
set -u
kind=${1:?kind}; n=${2:?count}; secs=${3:?seconds}; tree=${4:-$(cd "$(dirname "$0")/../.." && pwd)}
# every child is killed when this script exits, is interrupted or is terminated (a stopped run leaves no hogs)
kids=()
# timeout's own children (the hog) are killed first: killing timeout alone would orphan them
cleanup() { for k in "${kids[@]}"; do pkill -KILL -P "$k" 2>/dev/null; kill -KILL "$k" 2>/dev/null; done; }
trap cleanup EXIT INT TERM
case $kind in cpu|io|procs) ;; *) echo "unknown kind $kind" >&2; exit 2 ;; esac
for _ in $(seq 1 "$n"); do
  case $kind in
    cpu)
      timeout -s KILL "$secs" python3 -c 'while True: pass' & kids+=($!)
      ;;
    io)
      timeout -s KILL "$secs" bash -c 'while true; do git -C "$0" --no-optional-locks status --porcelain >/dev/null 2>&1; done' "$tree" & kids+=($!)
      ;;
    procs)
      timeout -s KILL "$secs" bash -c 'while true; do /bin/true; /bin/true; sleep 0.01; done' & kids+=($!)
      ;;
  esac
done
wait
