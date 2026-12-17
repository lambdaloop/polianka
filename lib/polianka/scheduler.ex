defmodule Polianka.Scheduler do
  @moduledoc """
  The cluster job scheduler the hub knows, picked by the `job_scheduler` setting: `"lsf"` (IBM LSF: `bsub`,
  `bjobs`, `bkill` ...) or `"none"` (the default: no scheduler, no job commands, no job watches).

  Every reader asks here instead of naming LSF itself: the broker (which programs a `jobs` grant covers and
  which reads need no grant), the job ids kept from a submit, kill and status commands, the per-topic job caps,
  the trusted scheduler install dir, the `kind: job` watch check, the tool summary of a submit, and the agent
  text that names the scheduler (`sub/1`). The setting is read on every call, so a config reload applies at once.

  Where a job runs is not part of the profile: a command or watch with no `ssh <host>` runs on the hub machine
  (a local LSF), one with it runs on that host.
  """
  alias Polianka.Config

  @names ~w(lsf none)

  @lsf_programs ~w(bsub bjobs bkill bpeek bhosts bqueues bacct bmod)
  @lsf_read ~w(bjobs bpeek bqueues bacct bhosts squeue)
  # a grant for one scheduler command covers the others; the Slurm names stay as they always were
  @lsf_family ~w(bsub bjobs bkill bpeek bhosts bqueues bacct bmod sbatch squeue scancel)
  @lsf_open ~w(PEND RUN PSUSP USUSP SSUSP WAIT)

  @lsf_awk ~S"""
  awk '$1 ~ /^[0-9]+(\[[0-9]+\])?$/ {n++; if ($2=="DONE" && $3 ~ /^[1-9]/) e++; else if ($2=="DONE") d++; else if ($2=="EXIT") e++; else a++; next} /is not found/ {n++; l++; next} {o=$0} END {if (n==0) {print "jobs unknown: " o; exit 255} printf "jobs %d/%d finished: active=%d done=%d exit=%d lost=%d\n", d+e+l, n, a, d, e, l}'
  """

  @none_msg "no job scheduler configured (job_scheduler = none)"

  @doc "The accepted values of `job_scheduler`."
  def names, do: @names

  @doc "The configured scheduler: `\"lsf\"` or `\"none\"` (anything else reads as none)."
  def name do
    case Config.get(:job_scheduler) do
      n when n in @names -> n
      _ -> "none"
    end
  end

  @doc "Is a scheduler configured?"
  def enabled?, do: name() != "none"

  @doc "The programs a bare `job_hosts` host stands for (`[]`: a bare host grants nothing)."
  def programs, do: by_name(lsf: @lsf_programs, none: [])

  @doc "Scheduler reads that run without a grant on a named host (`bjobs`, `bpeek` ...)."
  def read, do: by_name(lsf: @lsf_read, none: [])

  @doc "Scheduler programs one grant covers together."
  def family, do: by_name(lsf: @lsf_family, none: [])

  @doc "Job states that still hold a slot against the job caps."
  def open_states, do: by_name(lsf: @lsf_open, none: [])

  @doc "Does this argv submit a job (the submit program, locally or after `ssh <host>`)?"
  def submit?(argv) do
    subs = by_name(lsf: ["bsub"], none: [])
    subs != [] and Enum.any?(List.wrap(argv), &(Path.basename(to_string(&1)) in subs))
  end

  @doc "Job ids in a submit's output."
  def job_ids(output) when is_binary(output) do
    if name() == "lsf",
      do: ~r/Job <(\d+)> is submitted/ |> Regex.scan(output) |> Enum.map(&List.last/1),
      else: []
  end

  def job_ids(_), do: []

  @doc "The command killing `ids` (nil without a scheduler)."
  def kill_cmd(ids), do: by_name(lsf: ["bkill" | ids], none: nil)

  @doc "The command listing `ids` as `id state` lines (nil without a scheduler)."
  def status_cmd(ids), do: by_name(lsf: ["bjobs", "-noheader", "-o", "jobid stat"] ++ ids, none: nil)

  @doc """
  Is `dir` the scheduler's own install dir, trusted like a system dir (LSF: `/misc/lsf/<version>/<arch>/bin`)?
  A dot segment could walk out of it (`/misc/lsf/../../home/x/bin`), so the dir must be spelt without one.
  """
  def bin_dir?(dir) do
    name() == "lsf" and
      case Path.split(dir) do
        ["/", "misc", "lsf" | rest] ->
          rest != [] and List.last(rest) == "bin" and not Enum.any?(rest, &(&1 in [".", ".."]))

        _ ->
          false
      end
  end

  @doc "A short summary of a submit's output (`job 123 on short`), nil when it is not one."
  def summary(text) when is_binary(text) do
    with "lsf" <- name(),
         [_, id, q] <- Regex.run(~r/Job <(\d+)> is submitted to (?:default )?queue <([^>]+)>/, text) do
      "job #{id} on #{q}"
    else
      _ -> nil
    end
  end

  def summary(_), do: nil

  @doc """
  The read-only check of a `kind: job` watch over `ids` (validated by the caller), with the exit code column when
  `typed`, over ssh when `host` is set. `{:ok, check}` or `{:error, message}` without a scheduler.
  """
  def watch_check(ids, typed, host) do
    if name() == "lsf" do
      fields = if typed, do: "jobid stat exit_code", else: "jobid stat"
      q = "bjobs -a -noheader -o '#{fields}' #{Enum.join(ids, " ")} 2>&1"
      q = if host, do: ~s(ssh -o BatchMode=yes -o ConnectTimeout=20 #{host} "#{q}" 2>&1), else: q
      {:ok, "#{q} | #{String.trim(@lsf_awk)}"}
    else
      {:error, @none_msg}
    end
  end

  @doc "The refusal of a job watch or job route without a scheduler."
  def none_message, do: @none_msg

  @doc "The example login host the agent text names (`job_host_example`, may be empty)."
  def host_example, do: to_string(Config.get(:job_host_example) || "")

  @doc """
  The scheduler sentences of the agent text. Under `lsf` they are the text the hub always had; under `none` they
  name no scheduler, host or cluster.
  """
  def words do
    if name() == "lsf" do
      ex = host_example()

      %{
        route_for: "cluster jobs (bsub, bjobs, bkill), push, upload, deleting data you did not create",
        argv_example: "['bsub', ...]",
        long_work: "use bsub for long work",
        detached_tail: ", or use sbatch or bsub for long work",
        ssh_keys: ~w(ssh bjobs bsub cluster lsf),
        ssh_hint: "Cluster jobs and ssh",
        watch_route?: true,
        job_templates: "lsf_job, training_run, ",
        job_kind: "kind job (LSF job ids), ",
        job_check:
          "job: LSF jobs, give jobs (+ host to ssh to#{if ex != "", do: ", e.g. " <> ex}); fills check/done/fail/progress. ",
        job_ids_param: "kind job: LSF job ids",
        job_host_param: "kind job: host to run bjobs on over ssh",
        job_fact: "check jobs with ssh login2 bjobs"
      }
    else
      %{
        route_for: "push, upload, deleting data you did not create",
        argv_example: "['git', 'push', ...]",
        long_work: "keep long work in the foreground (a local_run watch can follow its exit file)",
        detached_tail: "",
        ssh_keys: ~w(ssh cluster),
        ssh_hint: "ssh",
        watch_route?: false,
        job_templates: "",
        job_kind: "",
        job_check: "",
        job_ids_param: "kind job: unused (#{@none_msg})",
        job_host_param: "kind job: unused (#{@none_msg})",
        job_fact: "test data is under /data/shared/tests"
      }
    end
  end

  @placeholders ~w(job_templates job_kind job_check job_ids_param job_host_param job_fact)a

  @doc "Fill the scheduler placeholders (`{{job_kind}}` ...) of a text; other text passes unchanged."
  def sub(text) when is_binary(text) do
    if String.contains?(text, "{{job_") do
      w = words()
      Enum.reduce(@placeholders, text, fn k, acc -> String.replace(acc, "{{#{k}}}", w[k]) end)
    else
      text
    end
  end

  def sub(other), do: other

  defp by_name(opts), do: Keyword.fetch!(opts, String.to_existing_atom(name()))
end
