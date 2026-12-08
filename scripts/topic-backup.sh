#!/usr/bin/env bash
# topic-backup.sh TOPIC : a verified copy of TOPIC's store (its node's, or the hub's), Polianka.Records.Backup
set -euo pipefail
RPC=${RECORDS_RPC:-"$(cd "$(dirname "$0")" && pwd)/rehearsal/rpc.sh"}
[ $# -eq 1 ] && [[ $1 =~ ^[A-Za-z0-9_.:@/-]+$ ]] || { echo "usage: topic-backup.sh TOPIC" >&2; exit 2; }
out=$("$RPC" "Polianka.Records.Backup.cli_backup(\"$1\")") || { printf '%s\n' "$out"; exit 1; }
printf '%s\n' "$out"
if grep -q '^topic-backup: no ' <<<"$out"; then exit 1; fi
