#!/usr/bin/env bash
# Run the e2e suites in their own pid namespace, so no signal sent by a test,
# a copied TS root or a jcode daemon can reach processes outside it (the
# caller's agent host shares a process group with its sandbox). All processes
# die with the namespace.
# usage: e2e/run_isolated.sh [mix test args...]   (default: e2e)
set -euo pipefail
cd "$(dirname "$0")/.."
args=("$@"); [ ${#args[@]} -eq 0 ] && args=(e2e)
exec bwrap --dev-bind / / --proc /proc --unshare-pid --die-with-parent --new-session \
  mix test --include e2e "${args[@]}"
