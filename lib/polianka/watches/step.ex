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

  @doc "Which extra observations this check needs, given its main result: a subset of [:size, :idle]."
  def wants(w, r, t) do
    s = w["spec"]

    if (r.error or fail_reason(w, r)) || Core.cond_matches(s["done_when"], r) do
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

    %{w | "checks" => c, "updated_at" => Core.iso(t)}
  end

  @doc """
  Why the fail rule fires on an ok check, or nil. The fail regex counts only output lines beyond the baseline the
  registration dry run stored (see baseline/2); exit_code and json rules fire at once.
  """
  def fail_reason(w, r) do
    s = w["spec"]["fail_when"]
    rest = if is_map(s), do: Map.delete(s, "regex"), else: s
    Core.cond_matches(rest, r) || regex_reason(w, r)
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
      if e["consecutive"] >= 3 and e["alerted_at"] == nil do
        {put_in(w["alerts"]["error"]["alerted_at"], Core.iso(t)),
         [
           {:event, "error", r,
            "check failed to run #{e["consecutive"]} times: #{Core.truncate(String.trim(r.stderr), 120)}"}
         ]}
      else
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
      why = Core.cond_matches(w["spec"]["done_when"], r) -> {w, [{:end, "done", r, why} | fx]}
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

      if t - grew >= sw["no_log_growth"] * 1000 and
           (a["alerted_at"] == nil or t - Core.parse_iso(a["alerted_at"]) >= realert) do
        w =
          put_in(w["alerts"]["stalled"], %{
            "active" => true,
            "since" => a["since"] || Core.iso(grew),
            "alerted_at" => Core.iso(t)
          })

        {w, [{:event, "stalled", obs.result, "no log growth for #{Core.fmt_dur((t - grew) / 1000)}"} | fx]}
      else
        {w, fx}
      end
    else
      {w, fx}
    end
  end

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
