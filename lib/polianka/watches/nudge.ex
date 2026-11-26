defmodule Polianka.Watches.Nudge do
  @moduledoc """
  The post-turn watch nudge (TS root.ts watchNudge, children.ts post-turn): a session that started a
  compute_submit/download intent this run but registered no watch for it gets one `polianka.watch_nudge`
  system message per run. Pure: the host passes the node's intents, armed watches and the run start.
  """

  @jobs ~w(compute_submit download)

  @doc "Intents of `node` begun since `run_start_ms` that no watch covers."
  def unwatched(intents, watches, node, run_start_ms) do
    Enum.filter(intents, fn i ->
      i["node"] == node and i["action"] in @jobs and (ms(i["began_at"]) || 0) >= run_start_ms and
        not Enum.any?(watches, &covers?(&1, i))
    end)
  end

  defp covers?(w, i) do
    w["intent"] == i["id"] or
      (is_binary(v = job_value(i)) and v != "" and
         String.contains?(to_string(get_in(w, ["spec", "check"]) || w["check"] || ""), v))
  end

  # the job id / destination the intent produced (details.job_id / dest), which a check would mention
  defp job_value(i) do
    d = i["details"] || %{}

    d =
      if is_binary(d),
        do:
          (case JSON.decode(d) do
             {:ok, m} when is_map(m) -> m
             _ -> %{}
           end),
        else: d

    d["job_id"] || d["jobid"] || d["dest"]
  end

  @doc "The nudge text for the first unwatched intent, or nil (nil also when already nudged this run)."
  def text(intents, watches, node, run_start_ms, nudged? \\ false) do
    case !nudged? && unwatched(intents, watches, node, run_start_ms) do
      [i | _] ->
        job = if i["action"] == "download", do: "a download", else: "a cluster job"

        "[polianka] You started #{job} (intent #{i["id"]}) this turn but registered no watch. Register one with\nhub_watch now (check/done_when/fail_when from the ledger card or your skill), then end the turn."

      _ ->
        nil
    end
  end

  defp ms(n) when is_integer(n), do: n

  defp ms(s) when is_binary(s),
    do:
      (case DateTime.from_iso8601(s) do
         {:ok, d, _} -> DateTime.to_unix(d, :millisecond)
         _ -> nil
       end)

  defp ms(_), do: nil
end
