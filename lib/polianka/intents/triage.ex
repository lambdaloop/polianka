defmodule Polianka.Intents.Triage do
  @moduledoc """
  In-doubt side effects at a restart (TS watch/indoubt.ts + root.ts recovery, 04 §5; G40, B85).

  Pure. Lili is never the answer: harmless and stale entries are closed with one muted line,
  risky ones go to the session that began them (or the manager when that session is gone), and
  the manager asks her only if it truly cannot tell.

  `plan/3` takes the open intents (projection `intents` rows, or TS-shaped records), an owner
  lookup `node -> %{"id", "name", "state" => "live" | "done" | "manager"} | nil` and the time
  (ms), and returns the events to record, the wakes per owner and the manager's lines.

  `session_action/1` (B85) decides what a restart does with a session: finished ones are left
  idle (no Retry/Stop card, no start); only sessions the restart itself interrupted come back.
  """

  @setup ~r/\b(pixi|pip3?|uv|npm|pnpm|yarn|conda|mamba|cargo|poetry)\s+(install|add|sync|ci|update|fetch|build|env\s+create)\b|\bpixi\s+run\b|\bgit\s+(clone|fetch|pull)\b/
  @read ~r/^\s*(cat|ls|head|tail|grep|rg|find|stat|du|df|wc|file|readlink|echo|test|\[)\b/
  @risky ~r/\b(rm|rmdir|mv|dd|truncate|shred|kill|pkill|scp|rsync|rclone|sftp|bsub|sbatch|qsub)\b|\bgit\s+(push|reset|clean|checkout\s+--)\b|\b(npm|twine|gh)\s+(publish|upload|release)\b|\bpixi\s+(clean|rm|remove)\b|>\s*[^\s&|]/

  def stale_after_ms, do: Polianka.Config.get(:triage_stale_ms)

  @doc "An intent still in doubt: begun and never ended."
  def open?(rec), do: rec["outcome"] in [nil, ""] and rec["ended_at"] in [nil, ""] and rec["end"] == nil

  defp details(rec), do: rec["details"] || %{}
  defp cmd(rec), do: to_string(details(rec)["cmd"] || rec["cmd"] || "")

  @doc "Running it again does no harm (setup, reads, a plain download)."
  def harmless?(rec) do
    d = details(rec)
    c = cmd(rec)

    cond do
      d["idempotent"] == true ->
        true

      rec["action"] == "download" ->
        not Regex.match?(@risky, Regex.replace(~r/\b(?:curl|wget)\b[^|;&\n]*/, c, ""))

      rec["action"] != "custom" or c == "" ->
        false

      true ->
        segs = c |> String.split(~r/&&|\|\||[;\n]/) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

        segs != [] and
          Enum.all?(
            segs,
            &((Regex.match?(@setup, &1) or Regex.match?(@read, &1) or Regex.match?(~r/^cd\s/, &1)) and
                not Regex.match?(@risky, &1))
          )
    end
  end

  @doc "`{:auto | :owner | :manager, reason}` for one in-doubt intent."
  def triage(rec, owner, now_ms) do
    age = now_ms - ts_ms(rec["ended_at"] || rec["began_at"] || rec["ts"], now_ms)

    cond do
      harmless?(rec) -> {:auto, "harmless to repeat"}
      age > Polianka.Config.get(:triage_stale_ms) -> {:auto, "stale (#{round(age / 3_600_000)} h old)"}
      owner == nil or owner["state"] == "done" -> {:manager, "its session is gone"}
      owner["state"] == "manager" -> {:manager, "the manager's own"}
      true -> {:owner, "#{owner["name"]} began it"}
    end
  end

  @doc "The wake text for whoever has to settle an entry."
  def settle_text(rec, owner_name, for_manager \\ false) do
    d = details(rec)

    what =
      (d["cmd"] || d["summary"] || rec["cmd"] || rec["summary"] || rec["action"])
      |> to_string()
      |> String.replace(~r/\s+/, " ")
      |> trunc(200)

    verify = if d["verify_cmd"], do: " Its verify command: `#{trunc(to_string(d["verify_cmd"]), 160)}`.", else: ""
    at = (rec["began_at"] || rec["ts"] || "") |> to_string() |> String.slice(11, 5)

    "[polianka recovery] The root restarted while this #{rec["action"]} was in flight and nobody saw how it ended" <>
      if(for_manager, do: " (it was #{owner_name}'s)", else: "") <>
      ": \"#{what}\" (intent #{rec["id"]}, #{at}Z).#{verify} " <>
      "Check whether it happened (output files, the job list, remote state), then settle it: intent_end({id: \"#{rec["id"]}\", outcome: \"ok\"}) if it happened, outcome \"failed\" if it did not. " <>
      "Don't re-run it before you've checked. If you cannot tell, say so in your next message to the manager (it decides, and asks Lili only if it must)."
  end

  @doc """
  The recovery plan for the open intents: `%{events, wakes, for_manager, closed, handed}`.
  `events` are `{type, node, payload}` (`intent.completed` with verdict unknown, by recovery);
  `wakes` is `%{node => text}` for live owners; `for_manager` holds settle texts for the
  manager. Nothing in it is ever addressed to Lili.
  """
  def plan(intents, owner_of, now_ms) do
    intents
    |> Enum.filter(&open?/1)
    |> Enum.sort_by(&{&1["began_at"] || &1["ts"] || "", &1["id"]})
    |> Enum.reduce(%{events: [], wakes: %{}, for_manager: [], closed: [], handed: []}, fn i, acc ->
      owner = owner_of.(i["node"])
      who = (owner && owner["name"]) || i["node"] || "?"
      {kind, reason} = triage(i, owner, now_ms)
      acc = %{acc | events: acc.events ++ [recovery_event(i, kind, reason)]}
      settle(kind, i, who, reason, acc)
    end)
  end

  # the `intent.completed` event that closes an open intent with verdict unknown, by recovery
  defp recovery_event(i, kind, reason) do
    why = %{"summary" => "#{kind}: #{reason}", "by" => "rule", "rule" => "recovery:#{kind}"}

    {"intent.completed", i["node"],
     %{
       "intent" => i["id"],
       "outcome" => "unknown",
       "verdict" => "unknown",
       "by" => "recovery",
       "note" => "#{kind}: #{reason}",
       "why" => why,
       "extracted" => %{}
     }}
  end

  defp settle(:auto, i, who, reason, acc) do
    summary = trunc(to_string(details(i)["summary"] || cmd(i)), 120)

    %{
      acc
      | closed: acc.closed ++ ["#{who}: #{i["action"]} \"#{trunc(cmd(i) |> default(summary), 60)}\" closed (#{reason})"]
    }
  end

  defp settle(:owner, i, who, _reason, acc) do
    summary = trunc(to_string(details(i)["summary"] || cmd(i)), 120)

    %{
      acc
      | handed: acc.handed ++ ["#{who}: #{i["action"]} (#{summary})"],
        wakes: Map.update(acc.wakes, i["node"], settle_text(i, who), &(&1 <> "\n\n" <> settle_text(i, who)))
    }
  end

  defp settle(:manager, i, who, _reason, acc), do: %{acc | for_manager: acc.for_manager ++ [settle_text(i, who, true)]}

  @doc """
  B85: what a restart does with a session. `:none` for finished / Lili-stopped ones (no Retry
  card, no start), `:continue` for one the restart interrupted mid-turn, `:idle` for an idle
  one that still has outstanding work (watch, job, child, queued input), else `:leave_idle`.
  """
  def session_action(s) do
    status = s["status"]
    reason = s["status_reason"]
    # TS root.ts recovery: outstanding work (Root.Outstanding over the session's facts) decides
    facts = s["facts"]
    v = if is_map(facts), do: Polianka.Root.Outstanding.outstanding_work(facts), else: %{resume: false, excluded: nil}
    in_process? = is_map(facts) and Polianka.Root.Outstanding.in_process_work(facts)
    outstanding? = s["outstanding"] == true or (s["pending_inputs"] || []) != [] or v.resume

    cond do
      status in ~w(complete completed done stopped removed) -> :none
      s["completing"] == true -> :none
      status == "paused" and reason not in ["root_exit", "root_crash"] -> :none
      v.excluded == "lili_stopped" and (s["pending_inputs"] || []) == [] -> :leave_idle
      s["mid_turn"] == true or s["was"] in ["working", "running"] -> :continue
      v.resume and in_process? -> :continue
      outstanding? -> :idle
      true -> :leave_idle
    end
  end

  @doc "Only an interrupted (not finished) session may be offered a Retry/Stop card."
  def retry_card?(s), do: session_action(s) == :continue and s["start_failed"] == true

  defp default("", d), do: d
  defp default(v, _), do: v

  defp ts_ms(nil, now), do: now
  defp ts_ms(n, _) when is_integer(n), do: n

  defp ts_ms(s, now) do
    case DateTime.from_iso8601(to_string(s)) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> now
    end
  end

  defp trunc(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)
end
