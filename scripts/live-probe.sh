#!/usr/bin/env bash
# Read-only probe of one topic and one session on the core, through the hub run (the core's own cookie).
# Prints whether the topic's table is ready, the sessions row for the session, which topic the page resolves
# the session to, and what the session page reads. Each step runs alone: a step that raises is printed and the
# rest still run. Changes no store row. Usage: live-probe.sh TOPIC SESSION. Exit 2 on bad ids, 1 when the rpc
# fails or the probe prints no RESULT line.
set -euo pipefail
TOPIC=${1:-}
SESSION=${2:-}
case "$TOPIC" in
  ""|*[!A-Za-z0-9_.-]*) echo "usage: live-probe.sh TOPIC SESSION (topic id: letters, digits, _ . -)" >&2; exit 2 ;;
esac
case "$SESSION" in
  s_|s_*[!A-Za-z0-9]*) echo "usage: live-probe.sh TOPIC SESSION (session id: s_ then letters and digits)" >&2; exit 2 ;;
  s_*) ;;
  *) echo "usage: live-probe.sh TOPIC SESSION (session id: s_ then letters and digits)" >&2; exit 2 ;;
esac
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXPR=$(cat <<EOF
tid = "$TOPIC"
sid = "$SESSION"
step = fn label, f ->
  try do
    IO.puts(label <> " " <> inspect(f.(), limit: 20, printable_limit: 200))
  catch
    kind, e -> IO.puts(label <> " raised " <> inspect({kind, e}, limit: 10, printable_limit: 200))
  end
end
step.("probe", fn -> {tid, sid} end)
step.("whereis", fn -> Polianka.Topic.whereis(tid) end)
step.("ready", fn -> {Polianka.Topic.Tables.ready?(tid), Polianka.Topic.Tables.seq(tid)} end)
step.("tables.row sessions", fn -> Polianka.Topic.Tables.row(tid, "sessions", sid) end)
step.("page topic_of", fn -> PoliankaWeb.Read.Topics.topic_of(sid) end)
step.("page read.node", fn -> PoliankaWeb.Read.node(sid) end)
step.("page data.read node", fn -> PoliankaWeb.Components.Data.read(:node, [sid]) end)
step.("machine running", fn -> Polianka.Machine.Pages.running?() end)
step.("machine lookup", fn -> Polianka.Machine.Pages.lookup(sid) end)
step.("page select.machine", fn -> PoliankaWeb.Read.Select.machine(sid) end)
step.("page select.node", fn -> PoliankaWeb.Read.Select.node(sid) end)
step.("machine home node", fn ->
  case PoliankaWeb.Read.Select.machine(sid) do
    nil -> :not_on_machine_path
    t -> Polianka.Machine.Pages.call(t, {:home, :node, sid, []})
  end
end)
IO.puts("RESULT probe done")
EOF
)
rc=0
OUT=$(bash "$HERE/rehearsal/rpc.sh" "$EXPR" 2>&1) || rc=$?
printf '%s\n' "$OUT"
case "$OUT" in
  *"RESULT probe done"*) ;;
  *) rc=1 ;;
esac
exit "$rc"
