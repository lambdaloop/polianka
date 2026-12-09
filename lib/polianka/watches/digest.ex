defmodule Polianka.Watches.Digest do
  @moduledoc """
  The text a watch sends: the check digest (header, trigger, hint, log counters, check output, log tail) and the
  wake message the owner reads. Pure; split out of `Polianka.Watches.Core`, which delegates to it.
  """

  alias Polianka.Watches.Core

  @doc "A cause and the next step for a known check error (a refused sandbox, a failed hub ssh), or nil."
  def error_hint(stderr) do
    s = to_string(stderr || "")

    cond do
      s =~ "owner's sandbox is unknown" ->
        "Hint: the hub could not find this session's sandbox, so the check was refused and did not run. The reason after 'unknown:' says why. The watch keeps retrying with backoff (up to 15 min) and runs again once the sandbox resolves. If it still refuses, the owner session has probably ended or was relaunched without its sandbox: hub_unwatch the watch and re-register it with hub_watch, or ask the manager."

      s =~ "owner's sandbox could not be built" ->
        "Hint: this session's sandbox exists but could not be built for the check, so the check was refused and did not run. Ask the manager to look at the sandbox build error, then re-register the watch."

      s =~ ~r/Host key verification failed|known_hosts|Could not resolve hostname|Permission denied \(publickey/ ->
        "Hint: the hub's ssh to the cluster login node failed (host key, DNS or key), so the job check could not read the job. This is not a job failure: do not resubmit the job. Ask the manager to fix the hub's ssh access; the check runs again on its next retry."

      true ->
        nil
    end
  end

  @doc """
  Registration check of a spec's `digest` options: `log_counters` is a map of name => regex that compiles, and
  `tail_lines` a positive integer (either would crash the watch when it ends). `bad` raises.
  """
  def validate(nil, _bad), do: :ok

  def validate(%{} = d, bad) do
    case d["log_counters"] do
      nil -> :ok
      %{} = m -> Enum.each(m, fn {k, re} -> counter_regex!(k, re, bad) end)
      _ -> bad.("digest.log_counters: a map of name => regex")
    end

    tl = d["tail_lines"]
    unless tl == nil or (is_integer(tl) and tl > 0), do: bad.("digest.tail_lines: a positive integer")
    :ok
  end

  def validate(_, bad), do: bad.("digest: an object ({log_counters?, tail_lines?, extra_cmd?})")

  defp counter_regex!(k, re, bad) do
    ok? = is_binary(re) and match?({:ok, _}, Regex.compile(re, "im"))
    unless ok?, do: bad.("digest.log_counters.#{k}: not a valid regex")
  end

  @counters %{
    "oom" => "out of memory|OOM|CUDA out of memory",
    "nan" => "\\bnan\\b",
    "traceback" => "^Traceback",
    "error" => "\\berror\\b",
    "killed" => "\\bkilled\\b"
  }

  def digest(w, kind, r, trigger, now, owner_name) do
    ran = Core.fmt_dur((now - Core.parse_iso(w["created_at"])) / 1000)

    header =
      Core.truncate(
        "[watch #{w["name"]} · #{String.upcase(kind)} · ran #{ran}#{progress_text(w["progress"])} · checks #{w["checks"]["count"]} · owner #{owner_name}]",
        200
      )

    trig = Core.truncate("#{trigger}#{if r, do: " (check exit #{inspect_exit(r.exit)})", else: ""}", 200)
    hint = (r && error_hint(r.stderr)) || ""
    log_tail = Core.read_log_tail(Core.log_file(w), 64 * 1024)
    cnt = log_counts(w, log_tail)
    co = check_output(r)
    log_part = log_part(w, log_tail)

    out =
      [header, trig, hint, cnt, co, if(log_part != "", do: "--- log tail ---\n#{log_part}", else: "")]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    if byte_size(out) > 2048 do
      fixed = [header, trig, hint, cnt, co] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
      room = max(0, 2048 - byte_size(fixed) - 20)

      if log_part != "",
        do: "#{fixed}\n--- log tail ---\n#{Core.tail_bytes(log_part, room)}",
        else: binary_slice(fixed, 0, 2048)
    else
      out
    end
  end

  defp progress_text(p) do
    if p["pct"] != nil,
      do:
        " · #{p["pct"]}%" <>
          if(p["cur"] != nil and p["total"] != nil, do: " (#{p["label"] || ""}#{p["cur"]}/#{p["total"]})", else: ""),
      else: ""
  end

  @doc false
  def log_counts(_w, ""), do: ""

  def log_counts(w, log_tail) do
    counters = get_in(w, ["spec", "digest", "log_counters"]) || @counters

    counters
    |> Enum.flat_map(fn {k, re} ->
      case is_binary(re) && Regex.compile(re, "im") do
        {:ok, rx} -> ["#{k}=#{length(Regex.scan(rx, log_tail))}"]
        _ -> []
      end
    end)
    |> Enum.join(" ")
  end

  defp check_output(nil), do: ""

  defp check_output(r) do
    out =
      Core.tail_bytes(Core.clean(String.trim("#{r.stdout}#{if r.stderr != "", do: "\n#{r.stderr}", else: ""}")), 500)

    if out != "", do: "--- check output ---\n#{out}", else: ""
  end

  @doc false
  def log_part(_w, ""), do: ""

  def log_part(w, log_tail) do
    lines = Core.clean(log_tail) |> String.split("\n")
    n = length(lines)
    tb = Enum.find((n - 1)..max(0, n - 200)//-1, fn i -> String.starts_with?(Enum.at(lines, i), "Traceback") end)
    take = if tb, do: Enum.drop(lines, tb), else: Enum.take(lines, -tail_lines(w))
    Enum.join(take, "\n")
  end

  defp tail_lines(w) do
    case get_in(w, ["spec", "digest", "tail_lines"]) do
      n when is_integer(n) and n > 0 -> n
      _ -> 20
    end
  end

  defp inspect_exit(nil), do: "null"
  defp inspect_exit(n), do: n

  def wake_text(w, kind, digest, note, guard, now, owner_name) do
    ran = Core.fmt_dur((now - Core.parse_iso(w["created_at"])) / 1000)
    head = wake_head(kind, ran)

    ([
       "[polianka watch] #{w["name"]} — #{head} (#{w["id"]}, owner #{owner_name})#{if note, do: " #{note}", else: ""}",
       ~s(Your wake note: "#{w["spec"]["wake"]}")
     ] ++
       if(kind in ["failed", "error", "stalled", "idle", "broken", "unmatched"],
         do: [
           "This is an infrastructure event; decide whether it's an infra failure (OOM, node, quota) or a code/data failure before acting."
         ],
         else: []
       ) ++ ["Digest:", digest] ++ guard_line(guard, w["spec"]["guard"]))
    |> Enum.join("\n")
  end

  defp wake_head(kind, ran) do
    %{
      "done" => "DONE after #{ran}",
      "failed" => "FAILED after #{ran}",
      "expired" => "EXPIRED after #{ran}: timed out, condition not met",
      "broken" => "BROKEN: the check keeps failing",
      "unmatched" => "ENDED UNMATCHED: the work ended but neither done nor failed",
      "error" => "CHECK ERRORS (3 in a row)",
      "stalled" => "STALLED: log unchanged",
      "idle" => "IDLE",
      "near_limit" => "NEAR LIMIT (30 min left)"
    }[kind] || String.upcase(kind)
  end

  defp guard_line(guard, gname) do
    cond do
      guard && guard["state"] == "tripped" && guard["kind"] == "hard" ->
        ["Guard '#{gname}' hard-stopped (runaway): do not resubmit; the manager clears it after a diagnosis."]

      guard && guard["state"] == "tripped" ->
        [
          "Guard '#{gname}' tripped (advisory, not a block): diagnose before resubmitting; it clears on the next success, after a cooldown, or when you record a fact/dead_end."
        ]

      guard && guard["failures_in_a_row"] > 0 ->
        [
          "Guard '#{gname}': #{guard["failures_in_a_row"]} failed in a row (advisory trip at #{guard["threshold"]}; nobody has to reset it)."
        ]

      true ->
        []
    end
  end

  @doc """
  The c11 rule 4 backstop wake: an owner whose open watches raised no wake for 2 h gets one short wake listing each
  watch with its state, last check and next check.
  """
  def backstop_text(ws, now, owner_name) do
    rows =
      ws
      |> Enum.sort_by(& &1["name"])
      |> Enum.map(fn w ->
        c = w["checks"] || %{}
        last = if c["last_at"], do: "#{Core.fmt_dur((now - Core.parse_iso(c["last_at"])) / 1000)} ago", else: "never"
        nxt = if is_integer(c["next_at"]), do: "in #{Core.fmt_dur(max(0, c["next_at"] - now) / 1000)}", else: "?"
        "- #{w["name"]} (#{w["id"]}): #{w["state"] || "armed"}, last check #{last}, next check #{nxt}"
      end)

    Enum.join(["[polianka watch] no wake for 2 h for #{owner_name}; open watches:" | rows], "\n")
  end

  @wake_order ["failed", "broken", "unmatched", "error", "stalled", "idle", "done", "near_limit", "expired"]
  def wake_order(kind), do: Enum.find_index(@wake_order, &(&1 == kind)) || -1
end
