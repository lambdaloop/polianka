#!/usr/bin/env bash
# adopt.sh <topic-folder> <slug> : move a TS-hosted topic to the running Elixir hub (Polianka.Adopt.to_elixir).
# polianka-jcode runs this right after a new topic's manager is ready (new topics default to Elixir): the hub
# steps the interactive root aside (SIGUSR2) and the same terminal attaches its TUI to the hub's daemon.
# Prints the result; exit 0 only when the topic is adopted.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: adopt.sh <topic-folder> <slug>" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
f=$(printf %s "$1" | base64 -w0); s=$(printf %s "$2" | base64 -w0)
out=$("$HERE/rehearsal/rpc.sh" "r = Polianka.Adopt.to_elixir(Base.decode64!(\"$f\"), Base.decode64!(\"$s\")); IO.inspect(r); match?({:ok, _}, r) || IO.puts(\"ADOPT_FAILED\")")
echo "$out"
case "$out" in *ADOPT_FAILED*) exit 1 ;; esac
