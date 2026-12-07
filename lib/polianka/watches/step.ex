defmodule Polianka.Watches.Step do
  @moduledoc """
  The pure transition of one watch: `run(w, obs, t)` takes the watch row, one observation and the clock and
  returns the new row plus the effects to carry out, in order. No processes, no I/O, no clock reads, so every
  rule (fail/done, progress, error backoff, stall, idle, near-limit, expiry) is testable as a table.

  An observation is `%{result: r, size: integer | nil, idle: r | nil}`: `result` is the main check (a Runner
  result map), `size` the log size for stalled_when, `idle` the idle_when metric command result. `wants/3`
  says which extras a check needs, so the caller only runs those commands.

  Effects:
    * `{:recovered}`: the check runs again after an error alert
    * `{:progress, payload, takeaway}`: progress moved enough to publish
    * `{:event, kind, r, trigger}`: an alert (error, stalled, idle, near_limit)
    * `{:end, state, r, trigger}`: the watch ends (failed, done, expired); always last
  """
  alias Polianka.Watches.Core
  alias Polianka.Watches.Verdict

  @doc "Which extra observations this check needs, given its main result: a subset of [:size, :idle]."
  def wants(w, r, t) do
    s = w["spec"]

    if (r.error or fail_reason(w, r)) || done_reason(w, r) do
      []
    else
      if(is_map(s["stalled_when"]), do: [:size], else: []) ++
        if is_map(s["idle_when"]) and t >= (w["idle_next_at"] || 0), do: [:idle], else: []
    end
  end

  @doc "Record the main check result on the row (count, last_* fields)."
  def record(w, r, t) do
    c = w["checks"]

    c =
      Map.merge(c, %{
        "count" => c["count"] + 1,
        "last_at" => Core.iso(t),
        "last_exit" => r.exit,
        "last_ms" => r.ms,
        "last_excerpt" =>
          Core.truncate(
            Core.clean(String.trim("#{r.stdout}#{r.stderr}")) |> String.split("\n") |> List.last() |> to_string(),
            160
          )
      })

    %{w | "checks" => last_out(c, w, r), "updated_at" => Core.iso(t)}
  end

  # a typed job watch keeps its last check output so the verdict can be re-derived from the record (monitor)
  defp last_out(c, %{"spec" => %{"verdict" => "job"}}, r), do: Map.put(c, "last_out", binary_part_safe(r.stdout, 4000))
  defp last_out(c, _w, _r), do: c

  defp binary_part_safe(s, n) when is_binary(s) do
    s = String.slice(s, 0, n)
    if String.valid?(s), do: s
  end

  defp binary_part_safe(_, _), do: nil

  @doc """
  Why the fail rule fires on an ok check, or nil. The fail regex counts only output lines beyond the baseline the
  registration dry run stored (see baseline/2); exit_code and json rules fire at once.
  """
  def fail_reason(%{"spec" => %{"verdict" => "job"}} = w, r) do
    case job_verdict(w, r) do
      {:failed, why} -> why
      _ -> nil
    end
  end

  def fail_reason(w, r) do
    s = w["spec"]["fail_when"]
    rest = if is_map(s), do: Map.delete(s, "regex"), else: s
    Core.cond_matches(rest, r) || regex_reason(w, r)
  end

  @doc """
  Why the done rule fires, or nil. A typed job watch (`verdict: job`) is done only on the pure job verdict
  (`Polianka.Watches.Verdict`, c11 NoFalseDone): every job finished cleanly and every watched output clean.
  """
  def done_reason(%{"spec" => %{"verdict" => "job"}} = w, r) do
    if job_verdict(w, r) == :done, do: "all jobs done, outputs clean"
  end

  def done_reason(w, r), do: Core.cond_matches(w["spec"]["done_when"], r)

  @doc """
  Why a typed job watch ended unmatched, or nil (c11 rule 3): every job has finished (none active) but the verdict is
  neither done nor failed (a job the scheduler no longer reports as DONE or EXIT, outputs not all scanned).
  """
  def unmatched_reason(%{"spec" => %{"verdict" => "job"}} = w, r) do
    with false <- r.error,
         {:ok, %{active: 0, total: t}} when t > 0 <- Verdict.parse(r.stdout),
         {:unknown, why} <- job_verdict(w, r) do
      "work ended without a verdict: #{why}"
    else
      _ -> nil
    end
  end

  def unmatched_reason(_w, _r), do: nil

  defp job_verdict(w, r) do
    if r.error,
      do: {:unknown, "check error"},
      else: Verdict.decide(Verdict.parse(r.stdout), Verdict.want(w["spec"]))
  end

  @doc "Apply one observation. Returns {w, effects}."
  def run(w, obs, t) do
    r = obs.result
    w = w |> baseline(r) |> record(r, t)
    {w, fx} = if r.error, do: on_error(w, r, t), else: on_ok(w, obs, t)
    {w, Enum.reverse(fx)}
  end

  defp next_at(w, t, s), do: put_in(w, ["checks", "next_at"], t + round(s * 1000))

  # The first check is the registration dry run: lines that already match the fail regex are old text (a log tail,
  # an earlier run). They become the baseline (digest => count) and only matching lines that show up later can fail.
  # a typed job watch has no baseline: an error already present at registration is a failure (c11 NoFalseDone)
  defp baseline(%{"spec" => %{"verdict" => "job"}} = w, _r), do: w

  defp baseline(w, r) do
    case fail_regex(w) do
      re when is_binary(re) ->
        if (w["checks"]["count"] || 0) == 0,
          do: put_in(w, ["checks", "fail_base"], r |> matching_lines(re) |> Enum.frequencies_by(&digest/1)),
          else: w

      nil ->
        w
    end
  end

  defp regex_reason(w, r) do
    with re when is_binary(re) <- fail_regex(w),
         [_ | _] = fresh <- new_hits(matching_lines(r, re), w["checks"]["fail_base"] || %{}) do
      ~s(regex matched: "#{Core.truncate(hd(fresh), 80)}")
    else
      _ -> nil
    end
  end

  defp fail_regex(w) do
    case w["spec"]["fail_when"] do
      %{"regex" => re} when is_binary(re) and re != "" -> re
      _ -> nil
    end
  end

  # output lines (stdout then stderr) that match the regex, one at a time, as the regex's `m` flag reads them
  defp matching_lines(r, re) do
    rx = Regex.compile!(re, "m")
    "#{r.stdout}\n#{r.stderr}" |> String.split("\n") |> Enum.filter(&Regex.match?(rx, &1))
  end

  defp digest(line), do: Integer.to_string(:erlang.phash2(line, 4_294_967_296))

  # the matching lines not covered by the baseline counts (each baseline count covers one identical line)
  defp new_hits(hits, base) do
    {fresh, _} =
      Enum.reduce(hits, {[], base}, fn line, {acc, left} ->
        d = digest(line)

        case Map.get(left, d, 0) do
          n when n > 0 -> {acc, Map.put(left, d, n - 1)}
          _ -> {[line | acc], left}
        end
      end)

    Enum.reverse(fresh)
  end

  defp on_error(w, r, t) do
    e = w["alerts"]["error"]
    backoff = min(900, max(w["spec"]["every"], (w["checks"]["backoff_s"] || 0) * 2))
    e = %{e | "consecutive" => e["consecutive"] + 1, "since" => e["since"] || Core.iso(t)}
    w = w |> put_in(["alerts", "error"], e) |> put_in(["checks", "backoff_s"], backoff) |> next_at(t, backoff)

    {w, fx} =
      cond do
        # c11 rule 3: a template watch (error_after set) whose check errors that many times in a row is broken: final
        is_integer(w["spec"]["error_after"]) and e["consecutive"] >= w["spec"]["error_after"] ->
          {w,
           [
             {:end, "broken", r,
              "check failed #{e["consecutive"]} times in a row: #{Core.truncate(String.trim(r.stderr), 120)}"}
           ]}

        e["consecutive"] >= 3 and e["alerted_at"] == nil ->
          {put_in(w["alerts"]["error"]["alerted_at"], Core.iso(t)),
           [
             {:event, "error", r,
              "check failed to run #{e["consecutive"]} times: #{Core.truncate(String.trim(r.stderr), 120)}"}
           ]}

        true ->
          {w, []}
      end

    # a check that keeps erroring must still expire at max_runtime (TS 24c06ab)
    limits(w, fx, r, t)
  end

  defp on_ok(w, obs, t) do
    r = obs.result
    fx = if w["alerts"]["error"]["alerted_at"], do: [{:recovered}], else: []

    w =
      w
      |> put_in(["alerts", "error"], Core.fresh_alerts()["error"])
      |> put_in(["checks", "backoff_s"], 0)
      |> next_at(t, w["spec"]["every"])

    {w, prog} = Core.update_progress(w, r, t)
    fx = if prog, do: [{:progress, elem(prog, 0), elem(prog, 1)} | fx], else: fx

    cond do
      why = fail_reason(w, r) -> {w, [{:end, "failed", r, why} | fx]}
      why = done_reason(w, r) -> {w, [{:end, "done", r, why} | fx]}
      why = unmatched_reason(w, r) -> {w, [{:end, "unmatched", r, why} | fx]}
      true -> {w, fx} |> stall(obs, t) |> idle(obs, t) |> then(fn {w, fx} -> limits(w, fx, r, t) end)
    end
  end

  defp stall({w, fx}, obs, t) do
    sw = w["spec"]["stalled_when"]

    if is_map(sw) do
      size = Map.get(obs, :size)
      log = w["log"]

      w =
        if size != nil and size != log["size"],
          do:
            w
            |> put_in(["log"], %{log | "size" => size, "grew_at" => Core.iso(t)})
            |> put_in(["alerts", "stalled"], %{"active" => false, "since" => nil, "alerted_at" => nil}),
          else: w

      grew = Core.parse_iso(w["log"]["grew_at"]) || t
      a = w["alerts"]["stalled"]
      realert = (sw["realert_after"] || 7200) * 1000

      why =
        step_stall(w, sw, t) ||
          if t - grew >= sw["no_log_growth"] * 1000, do: "no log growth for #{Core.fmt_dur((t - grew) / 1000)}"

      if why != nil and (a["alerted_at"] == nil or t - Core.parse_iso(a["alerted_at"]) >= realert) do
        w =
          put_in(w["alerts"]["stalled"], %{
            "active" => true,
            "since" => a["since"] || Core.iso(grew),
            "alerted_at" => Core.iso(t)
          })

        {w, [{:event, "stalled", obs.result, why} | fx]}
      else
        {w, fx}
      end
    else
      {w, fx}
    end
  end

  # c11 training_run: no new step for `step_median_x` times the median step time (at least 3 step intervals seen,
  # never under a minute); the step alert resets with the next step
  defp step_stall(w, %{"step_median_x" => x}, t) when is_number(x) do
    p = w["progress"] || %{}

    with m when is_number(m) <- Core.step_median_ms(p),
         [last_at, cur] <- List.last(p["steps"]),
         limit = max(x * m, 60_000),
         true <- t - last_at >= limit do
      "no new step for #{Core.fmt_dur((t - last_at) / 1000)} (step #{cur}; #{x}x the median step time " <>
        "#{Core.fmt_dur(m / 1000)})"
    else
      _ -> nil
    end
  end

  defp step_stall(_w, _sw, _t), do: nil

  defp idle({w, fx}, obs, t) do
    iw = w["spec"]["idle_when"]

    if is_map(iw) and t >= (w["idle_next_at"] || 0) do
      w = put_in(w["idle_next_at"], t + round(iw["every"] * 1000))
      r = Map.get(obs, :idle) || %{stdout: ""}
      v = idle_metric(r)

      cond do
        v == nil ->
          {w, fx}

        if(iw["below"], do: v < iw["threshold"], else: v > iw["threshold"]) ->
          idle_breach({w, fx}, iw, {r, v}, t)

        true ->
          {put_in(w["alerts"]["idle"], Core.fresh_alerts()["idle"]), fx}
      end
    else
      {w, fx}
    end
  end

  defp idle_metric(r) do
    case Float.parse(String.trim(r.stdout || "")) do
      {f, _} -> f
      _ -> nil
    end
  end

  # the metric is past its threshold: alert once it has been for `for` seconds
  defp idle_breach({w, fx}, iw, {r, v}, t) do
    a = w["alerts"]["idle"]
    since = Core.parse_iso(a["below_since"]) || t
    w = put_in(w["alerts"]["idle"]["below_since"], Core.iso(since))

    if t - since >= iw["for"] * 1000 and a["alerted_at"] == nil do
      w =
        put_in(w["alerts"]["idle"], %{
          "active" => true,
          "since" => Core.iso(since),
          "alerted_at" => Core.iso(t),
          "below_since" => Core.iso(since)
        })

      {w,
       [
         {:event, "idle", r,
          "metric #{v} #{if iw["below"], do: "<", else: ">"} #{iw["threshold"]} for #{Core.fmt_dur((t - since) / 1000)}"}
         | fx
       ]}
    else
      {w, fx}
    end
  end

  @doc "max_runtime expiry and the near-limit alert 30 min before it."
  def limits(w, fx, _r, t) do
    created = Core.parse_iso(w["created_at"]) || t
    # time the node was down (resumed from a checkpoint) does not count against max_runtime
    limit = created + round((w["spec"]["max_runtime"] + (w["paused_s"] || 0)) * 1000)

    cond do
      t >= limit ->
        {w, [{:end, "expired", nil, "max_runtime #{Core.fmt_dur(w["spec"]["max_runtime"])} reached"} | fx]}

      t >= limit - 30 * 60_000 and w["alerts"]["near_limit"]["alerted_at"] == nil ->
        {put_in(w["alerts"]["near_limit"]["alerted_at"], Core.iso(t)),
         [{:event, "near_limit", nil, "max_runtime ends in #{Core.fmt_dur((limit - t) / 1000)}"} | fx]}

      true ->
        {w, fx}
    end
  end
end
