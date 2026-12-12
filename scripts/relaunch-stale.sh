#!/usr/bin/env bash
# Relaunch the stale-build jcode sessions on every topic of this machine. Dry run unless asked for "false".
# Runs on the core through the hub run (with the core's own cookie). The core hosts no session, so the
# expression asks each topic for its relaunch_stale, waits for that answer and prints it. Exit 1 only when
# a live topic fails (an error other than an offline node, or no build probe after 12 tries; printed as
# FAILED). A topic whose node is offline is printed as skipped and does not fail the run.
set -euo pipefail
DRY=${1:-true}
case "$DRY" in
  true|false) ;;
  *) echo "usage: relaunch-stale.sh [true|false]" >&2; exit 2 ;;
esac
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXPR=$(cat <<EOF
dry = "$DRY" == "true"
timeout = Polianka.Config.get(:topic_call_ms)
topics_dir = Path.join(Polianka.Config.get(:data_dir), "topics")
ids = topics_dir |> Polianka.TopicNode.Registry.read() |> Map.keys() |> Enum.sort()

command = fn ->
  %{"op" => "relaunch_stale", "args" => %{"dry_run" => dry}, "node" => nil, "actor" => "human", "via" => "web", "idem_key" => nil}
end

once = fn tid ->
  try do
    case Polianka.Topic.command(tid, command.(), timeout) do
      {:ok, %{"id" => id}} ->
        case Polianka.Topic.await_command(tid, id, timeout) do
          {:ok, %{"status" => "ok", "data" => %{} = d}} -> {:ok, d}
          {:ok, cmd} -> {:error, {cmd["status"], cmd["error"]}}
          {:error, e} -> {:error, e}
        end

      other ->
        {:error, other}
    end
  catch
    :exit, e -> {:error, {:exit, e}}
  end
end

settle = fn tid, tries, settle ->
  case once.(tid) do
    {:ok, %{"probed" => false}} when tries > 1 ->
      Process.sleep(5_000)
      settle.(tid, tries - 1, settle)

    other ->
      other
  end
end

offline? = fn e -> String.contains?(inspect(e), ["offline_node", "topic_node_down"]) end

report = fn tid ->
  case settle.(tid, 12, settle) do
    {:ok, %{"probed" => true} = d} ->
      IO.puts("#{tid}: current #{d["current"]} as of #{d["as_of"]} dry_run #{d["dry_run"]}")
      for r <- d["sessions"] || [], do: IO.puts("  #{r["session"]} #{r["state"]} #{r["action"]}")
      :ok

    {:ok, d} ->
      IO.puts("#{tid}: FAILED no build probe after 12 tries (probed #{inspect(d["probed"])})")
      :failed

    {:error, e} ->
      if offline?.(e) do
        IO.puts("#{tid}: skipped: node offline")
        :skipped
      else
        IO.puts("#{tid}: FAILED #{inspect(e)}")
        :failed
      end
  end
end

results = Enum.map(ids, report)
failed = Enum.count(results, &(&1 == :failed))
skipped = Enum.count(results, &(&1 == :skipped))

cond do
  ids == [] -> IO.puts("FAILED no topics in #{topics_dir}")
  failed > 0 -> IO.puts("RESULT FAILED #{failed} of #{length(ids)} topic(s)")
  skipped > 0 -> IO.puts("RESULT ok #{length(ids) - skipped} topic(s), #{skipped} skipped: node offline")
  true -> IO.puts("RESULT ok #{length(ids)} topic(s)")
end
EOF
)
rc=0
OUT=$(bash "$HERE/rehearsal/rpc.sh" "$EXPR" 2>&1) || rc=$?
printf '%s\n' "$OUT"
case "$OUT" in
  *"RESULT ok"*) ;;
  *) rc=1 ;;
esac
case "$OUT" in
  *FAILED*) rc=1 ;;
esac
exit "$rc"
