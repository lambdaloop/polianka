#!/usr/bin/env bash
# relaunch-stale.sh [true|false] : the hub action `relaunch-stale-sessions`.
# Runs the `relaunch_stale` node op in the running polianka-elixir node and prints one line per live session
# (name | id | role | launched->current | state | action). The argument is dry_run (default true): true only
# lists the plan; false queues every stale-build session, each restarted once its run is idle (a running turn,
# background task, ask, child process or swarm helper is never cut off). See lib/polianka/jcode/builds.ex.
set -euo pipefail
DRY=${1:-true}
case "$DRY" in true | false) ;; *) echo "usage: relaunch-stale.sh [true|false]" >&2; exit 2 ;; esac
HERE=$(cd "$(dirname "$0")" && pwd)
EXPR=$(cat <<EOF
names = Polianka.Edge.Runtime.sessions() |> Map.new(fn {k, s} -> {k, s["name"] || k} end)
r = Polianka.Edge.Runtime.handle(%{"op" => "relaunch_stale", "args" => %{"dry_run" => $DRY}})
if r["accepted"] == true do
  IO.puts("relaunch_stale dry_run=$DRY current=#{r["current"]} probed=#{r["probed"]} as_of=#{r["as_of"]}")
  for row <- r["sessions"] || [] do
    IO.puts(Enum.join([names[row["session"]] || row["session"], row["session"], row["role"], "#{row["launched"]}->#{row["current"]}", row["state"], row["action"]], " | "))
  end
else
  IO.puts("ERROR: " <> inspect(r))
end
:ok
EOF
)
# right after a reload the node has no probe yet: the first call starts it, ask again until it is done (about 60 s)
for _ in $(seq 1 12); do
  OUT=$(bash "$HERE/rehearsal/rpc.sh" "$EXPR")
  case "$OUT" in *"probed=false"*) sleep 5 ;; *) break ;; esac
done
echo "$OUT"
case "$OUT" in *"probed=false"*) echo "ERROR: no build probe after 60 s" ; exit 1 ;; esac
case "$OUT" in *"ERROR: "*) exit 1 ;; esac
