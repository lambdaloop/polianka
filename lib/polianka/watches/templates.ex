defmodule Polianka.Watches.Templates do
  @moduledoc """
  Watch templates (c11): a `kind` names the common job and fills the rest from a few fields, so a watch needs no
  hand-written shell or regex. Each template expands to one of the base kinds (`job`, `file`, `timer`, or a plain
  check) that `Polianka.Watches.Core` validates. Explicit fields always win over the template's defaults.

  Every template has a deadline (`max_runtime`) and reports a broken check after 2 errors in a row (`error_after`).

    * `lsf_job` or `cluster_job` (jobs, host?, outputs?, markers?): jobs of the configured scheduler
      (`job_scheduler`, `Polianka.Scheduler`; refused without one); done only when every job is DONE with exit 0 and every
      output is free of failure markers (the job verdict). 3 d.
    * `training_run` (jobs, log, host?, step_regex?, outputs?): an LSF training job with a log: progress from the
      log with an ETA from the median step time, stalled when no new step comes for 3x the median step time (or the
      log stops growing for 30 min), the log scanned for failure markers. 7 d.
    * `outputs` (dir, glob, count, jobs?, host?): `count` files matching `glob` in `dir`. With `jobs` it is an LSF
      job watch whose verdict also needs the count once the jobs ended (fewer files: failed), counted BEAM-side in
      the owner's folders; without, a check counts them every 2 min. `paths` (every listed file exists) still
      works. 1 d (with jobs 3 d).
    * `download_copy` (path, size): the file reaches `size` bytes; stalled when it stops growing (30 min). 1 d.
    * `local_run` (exit_file, log?): a local command run as `cmd > log 2>&1; echo $? > exit_file`: exit 0 is done,
      anything else failed. 1 d.
    * `service_up` (url): the URL answers with a 2xx status (read-only curl). 1 h.
    * `timer` (at | in): fires at the time. at + 1 h.

    * `wait_session` (session): another session's state; done when it reports done or ends. The hub reads it through
      its `session_status` callback (`fn session, owner -> {:ok, %{"state", "report"}} | {:error, why}`); a hub
      without one refuses the kind. 1 d.
  """

  # the default wake states plus the c11 final verdicts broken and unmatched
  @wake_on ~w(done failed broken unmatched stalled idle error near_limit expired)

  @doc "The default wake states (c11: every final verdict wakes, broken and unmatched included)."
  def wake_on, do: @wake_on

  @doc """
  The deadline (max_runtime, seconds) of a spec. `timeout` kills ONE check (at most 600 s). A caller who passes a longer
  one means "give up after that long": with no max_runtime of its own it becomes the deadline, so the watch ends
  `expired` (a wake, "timed out, condition not met") instead of running to the 14 d default.
  """
  def deadline(s, asked) do
    if asked > 600 and s["max_runtime"] in [nil, ""],
      do: asked,
      else: Polianka.Watches.Core.parse_duration(s["max_runtime"], 14 * 86_400)
  end

  @base ["job", "file", "timer", "check", nil, ""]
  @templates ~w(lsf_job cluster_job training_run outputs download_copy local_run service_up wait_session)

  # the kinds that need a job scheduler; cluster_job is an alias of lsf_job, accepted but not advertised
  @job_templates ~w(lsf_job cluster_job training_run)

  @doc "The template kinds offered with the configured job scheduler (beyond the base kinds job, file, timer, check)."
  def names do
    if Polianka.Scheduler.enabled?(), do: @templates -- ["cluster_job"], else: @templates -- @job_templates
  end

  @doc "Expand a template spec (string keys) into a base-kind spec; base kinds pass through. `bad` raises."
  def expand(%{"kind" => k} = s, _bad) when k in @base, do: s

  def expand(%{"kind" => k} = s, bad) when k in @templates, do: s |> fill(k, bad) |> Map.put("template", k)
  def expand(s, _bad), do: s

  defp fill(s, k, _bad) when k in ["lsf_job", "cluster_job"], do: defaults(s, %{"kind" => "job", "max_runtime" => "3d"})

  defp fill(s, "training_run", bad) do
    log = s["log"]
    unless path?(log), do: bad.("log: the training log path is required for kind training_run")

    defaults(s, %{
      "kind" => "job",
      "max_runtime" => "7d",
      "outputs" => [log],
      "progress" => %{
        "regex" => s["step_regex"] || "(?:step|iter|epoch)[ =:]+(?<cur>\\d+)\\s*/\\s*(?<total>\\d+)",
        "source" => "log",
        "log_path" => log
      },
      "stalled_when" => %{"no_log_growth" => "30m", "log_path" => log, "step_median_x" => 3}
    })
    |> Map.drop(["log", "step_regex"])
  end

  defp fill(%{"dir" => _} = s, "outputs", bad) do
    {dir, glob, count} = {s["dir"], s["glob"], s["count"]}
    unless path?(dir), do: bad.("dir: the folder the outputs land in (no quotes)")

    unless is_binary(glob) and Regex.match?(~r/^[A-Za-z0-9_.*?\[\]-]+$/, glob),
      do: bad.("glob: a file name pattern such as *.h5 (letters, digits, _ . - * ? [ ] only)")

    unless is_integer(count) and count > 0, do: bad.("count: how many matching files mark the work done")
    files = %{"dir" => dir, "glob" => glob, "count" => count}

    if s["jobs"] in [nil, []] do
      d = String.trim_trailing(dir, "/")

      defaults(s, %{
        "kind" => "check",
        "check" =>
          ~s|n=0; for f in '#{d}'/#{glob}; do [ -e "$f" ] && n=$((n+1)); done; echo "outputs $n/#{count} present"; | <>
            ~s|[ "$n" -ge #{count} ] && echo 'outputs complete'; true|,
        "done_when" => %{"regex" => "^outputs complete$"},
        "progress" => %{"regex" => "outputs (?<cur>\\d+)/(?<total>\\d+) present", "source" => "check"},
        "every" => "2m",
        "max_runtime" => "1d"
      })
      |> Map.drop(["dir", "glob", "count"])
    else
      # the job verdict (Verdict) also needs the `files` count once the jobs ended: fewer files is failed
      s |> defaults(%{"kind" => "job", "max_runtime" => "3d", "files" => files}) |> Map.drop(["dir", "glob", "count"])
    end
  end

  defp fill(s, "outputs", bad) do
    paths = List.wrap(s["paths"])
    unless paths != [] and Enum.all?(paths, &path?/1), do: bad.("paths: the output files to wait for (no quotes)")
    n = length(paths)
    tests = Enum.map_join(paths, "; ", &"[ -e '#{&1}' ] && n=$((n+1))")

    defaults(s, %{
      "kind" => "check",
      "check" => "n=0; #{tests}; echo \"outputs $n/#{n} present\"",
      "done_when" => %{"regex" => "^outputs #{n}/#{n} present$"},
      "progress" => %{"regex" => "outputs (?<cur>\\d+)/(?<total>\\d+) present", "source" => "check"},
      "every" => "2m",
      "max_runtime" => "1d"
    })
    |> Map.delete("paths")
  end

  defp fill(s, "download_copy", bad) do
    path = s["path"]
    size = s["size"]
    unless path?(path), do: bad.("path: the file being downloaded or copied (no quotes)")
    unless is_integer(size) and size > 0, do: bad.("size: the expected size in bytes")

    defaults(s, %{
      "kind" => "check",
      "check" =>
        "if [ -e '#{path}' ]; then b=$(stat -c %s '#{path}'); echo \"copied $b/#{size} bytes\"; " <>
          "[ \"$b\" -ge #{size} ] && echo 'copy complete'; else echo 'copied 0/#{size} bytes'; fi",
      "done_when" => %{"regex" => "^copy complete$"},
      "progress" => %{"regex" => "copied (?<cur>\\d+)/(?<total>\\d+) bytes", "source" => "check"},
      "stalled_when" => %{"no_log_growth" => "30m", "log_path" => path},
      "every" => "1m",
      "max_runtime" => "1d"
    })
    |> Map.drop(["path", "size"])
  end

  defp fill(s, "local_run", bad) do
    ef = s["exit_file"]
    unless path?(ef), do: bad.("exit_file: the file the run writes its exit status to (cmd; echo $? > file)")

    base = %{"kind" => "file", "path" => ef, "exit_code" => true, "max_runtime" => "1d"}

    base =
      if path?(s["log"]),
        do: Map.put(base, "stalled_when", %{"no_log_growth" => "30m", "log_path" => s["log"]}),
        else: base

    s |> defaults(base) |> Map.drop(["exit_file", "log"])
  end

  defp fill(s, "service_up", bad) do
    url = s["url"]

    unless is_binary(url) and Regex.match?(~r{^https?://[A-Za-z0-9.:/_%?=&~+-]+$}, url),
      do: bad.("url: an http(s) URL (plain characters only)")

    defaults(s, %{
      "kind" => "check",
      "check" => "curl -s -o /dev/null -m 20 -w 'status %{http_code}\\n' '#{url}' || echo 'status down'",
      "done_when" => %{"regex" => "^status 2\\d\\d$"},
      "every" => "1m",
      "max_runtime" => "1h"
    })
    |> Map.delete("url")
  end

  defp fill(s, "wait_session", bad) do
    sid = s["session"]

    unless is_binary(sid) and Regex.match?(~r/^[A-Za-z0-9_:.-]{1,128}$/, sid),
      do: bad.("session: the id of the session to wait for")

    # the check is never run as a shell command: the watch asks the hub's session_status callback (Watch.run_cmd)
    defaults(s, %{
      "kind" => "check",
      "check" => "session-status #{sid}",
      "done_when" => %{"regex" => "^session \\S+: (?:done|ended)$"},
      "every" => "1m",
      "max_runtime" => "1d"
    })
  end

  # the template's defaults under the caller's fields; every template reports a broken check after 2 errors
  defp defaults(s, d) do
    d
    |> Map.put("error_after", 2)
    |> Map.put("wake_on", @wake_on)
    |> Map.merge(s, fn _k, dv, sv -> if sv in [nil, ""], do: dv, else: sv end)
    |> Map.put("kind", d["kind"])
  end

  defp path?(p), do: is_binary(p) and p != "" and not String.contains?(p, ["'", "\n"])
end
