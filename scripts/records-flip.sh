#!/usr/bin/env bash
# records-flip.sh : the records migration switch from a shell (spec c13, Polianka.Records.Migrate)
#
#   scripts/records-flip.sh KIND TOPIC MODE     flip KIND on TOPIC to old|shadow|new and wait for the owner
#   scripts/records-flip.sh --status            every switch, its seen version, shadow counts, monitors
#   scripts/records-flip.sh --shadow KIND TOPIC the shadow report of KIND on TOPIC (asks the node for topic kinds)
#   scripts/records-flip.sh --rollback          force every kind on every topic to old (stored modes kept)
#   scripts/records-flip.sh --rollback off      clear the rollback flag: the stored modes apply again
#
# A per-topic rollback is a flip back: records-flip.sh KIND TOPIC old (never refused).
# Machine kinds (sandbox, task, release) are stored on the machine agent: run this against that node.
set -euo pipefail
RPC=${RECORDS_RPC:-"$(cd "$(dirname "$0")" && pwd)/rehearsal/rpc.sh"}

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# only plain names are passed into the Elixir expression
for a in "$@"; do
  [[ $a =~ ^[A-Za-z0-9_.:@/-]+$ ]] || { echo "records-flip: bad argument: $a" >&2; exit 2; }
done
lit() { printf '"%s"' "$1"; }

case "${1:-}" in
  --status) exec "$RPC" 'Polianka.Records.Migrate.print_status()' ;;
  --shadow)
    [ $# -eq 3 ] || usage
    exec "$RPC" "IO.inspect(Polianka.Records.Migrate.shadow_report($(lit "$2"), $(lit "$3")), pretty: true)" ;;
  --rollback)
    case "${2:-on}" in
      on) exec "$RPC" 'IO.inspect(Polianka.Records.Migrate.rollback_all())' ;;
      off) exec "$RPC" 'IO.inspect(Polianka.Records.Migrate.rollback_off())' ;;
      *) usage ;;
    esac ;;
  -h|--help|"") usage ;;
esac

[ $# -eq 3 ] || usage
case "$3" in old|shadow|new) ;; *) echo "records-flip: mode must be old, shadow or new" >&2; exit 2 ;; esac
exec "$RPC" "IO.inspect(Polianka.Records.Migrate.flip($(lit "$1"), $(lit "$2"), $(lit "$3")), pretty: true)"
