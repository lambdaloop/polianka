#!/usr/bin/env bash
# cgroup-move.sh plan | canary RUN_DIR | full : the hub actions cgroup-move-plan, cgroup-move-canary, cgroup-move-full.
# plan (read only) prints the daemon processes still in the node's unit by run and kind, and each left pid.
# canary RUN_DIR moves only the daemon processes of that run dir out of the unit into their own leaves.
# full moves every daemon process still in the unit. Each live write needs its own go (hub action gate).
# Nothing is signalled, restarted or killed; only cgroup membership changes. See lib/polianka/jcode/cgroup_move.ex.
# Exit 2 on bad arguments, 1 on ERROR. POLIANKA_RPC overrides the rpc helper (tests).
set -euo pipefail
usage() { echo "usage: cgroup-move.sh plan | canary RUN_DIR | full" >&2; exit 2; }
MODE=${1:-}
case "$MODE" in
  plan | full) [ $# -eq 1 ] || usage ;;
  canary) [ $# -eq 2 ] || usage ;;
  *) usage ;;
esac
RUN=${2:-}
if [ "$MODE" = canary ]; then
  case "$RUN" in /*) ;; *) echo "ERROR: RUN_DIR must be an absolute path" >&2; exit 2 ;; esac
  case "$RUN" in *[!A-Za-z0-9._/-]* | *..*) echo "ERROR: RUN_DIR has characters outside A-Za-z0-9._/- or a '..'" >&2; exit 2 ;; esac
  [ "$RUN" != / ] || { echo "ERROR: RUN_DIR cannot be /" >&2; exit 2; }
fi
HERE=$(cd "$(dirname "$0")" && pwd)
RPC=${POLIANKA_RPC:-$HERE/rehearsal/rpc.sh}
case "$MODE" in
plan)
EXPR=$(cat <<'EOF'
alias Polianka.Jcode.CgroupMove
kinds = fn rows -> rows |> Enum.frequencies_by(& &1.kind) |> Enum.sort() |> Enum.map_join(" ", fn {k, n} -> "#{k}=#{n}" end) end
case CgroupMove.plan() do
  {:ok, %{entries: es, left: left}} ->
    IO.puts("cgroup plan: daemon processes in the node unit=#{length(es)} left=#{length(left)}")
    IO.puts("kinds: daemons " <> kinds.(es) <> " | left " <> kinds.(left))
    for {run, rows} <- es |> Enum.group_by(& &1.run) |> Enum.sort() do
      IO.puts("run #{run}: #{length(rows)} processes (#{kinds.(rows)}) -> #{hd(rows).to || "no leaf dir"}")
    end
    for l <- left, do: IO.puts("left pid=#{l.pid} kind=#{l.kind}")
  {:error, r} -> IO.puts("ERROR: " <> inspect(r))
end
:ok
EOF
)
;;
canary)
EXPR=$(cat <<EOF
alias Polianka.Jcode.CgroupMove
run = "$RUN"
line = fn label, s -> "#{label}: moved=#{s.moved} gone=#{s.gone} refused=#{s.refused} skipped=#{s.skipped} already=#{s.already} left=#{length(s.left)}" end
if File.dir?(run) do
  case CgroupMove.move(run: run) do
    {:ok, s} ->
      IO.puts(line.("cgroup canary " <> run, s))
      for {r, c} <- s.runs, do: IO.puts("  run #{r}: moved=#{c.moved} gone=#{c.gone} refused=#{c.refused} skipped=#{c.skipped} already=#{c.already}")
    {:error, r} -> IO.puts("ERROR: " <> inspect(r))
  end
else
  IO.puts("ERROR: no run dir " <> run)
end
:ok
EOF
)
;;
full)
EXPR=$(cat <<'EOF'
alias Polianka.Jcode.CgroupMove
line = fn label, s -> "#{label}: moved=#{s.moved} gone=#{s.gone} refused=#{s.refused} skipped=#{s.skipped} already=#{s.already} left=#{length(s.left)}" end
case CgroupMove.move() do
  {:ok, s} ->
    IO.puts(line.("cgroup full move", s))
    for {r, c} <- s.runs, do: IO.puts("  run #{r}: moved=#{c.moved} gone=#{c.gone} refused=#{c.refused} skipped=#{c.skipped} already=#{c.already}")
    for l <- s.left, do: IO.puts("left pid=#{l.pid} kind=#{l.kind}")
  {:error, r} -> IO.puts("ERROR: " <> inspect(r))
end
:ok
EOF
)
;;
esac
OUT=$(bash "$RPC" "$EXPR" 2>&1) || { echo "$OUT"; echo "ERROR: rpc call failed" >&2; exit 1; }
echo "$OUT"
case "$OUT" in *"ERROR: "*) exit 1 ;; esac
