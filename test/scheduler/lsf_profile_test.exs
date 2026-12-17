defmodule Polianka.Scheduler.LsfProfileTest do
  # job_scheduler = "lsf" behaves exactly as the hub did before the setting existed: every value below is compared
  # with test/fixtures/scheduler/lsf_golden.term, captured from main before the change by capture_golden.exs
  use ExUnit.Case, async: false
  alias Polianka.Broker.{JobKill, RemoteCommand, ShellRun}
  alias Polianka.Config
  alias Polianka.Watches.Core

  @golden "test/fixtures/scheduler/lsf_golden.term" |> File.read!() |> :erlang.binary_to_term()

  setup do
    Config.put_test(:job_scheduler, "lsf")
    Config.put_test(:job_host_example, "login1.int.janelia.org")
  end

  defp watch(s) do
    Core.normalize(Map.merge(%{"name" => "j", "wake" => "w"}, s))
    |> Map.take(~w(check done_when fail_when progress every verdict outputs max_runtime kind))
  end

  test "job grants: a bare host stands for the LSF commands" do
    assert Polianka.Access.job_patterns(%{"job_hosts" => ["login1.int.janelia.org", "h2: python", "*"]}) ==
             @golden.job_programs
  end

  test "kill and status commands, local and over ssh" do
    assert JobKill.kill_argv(["bsub", "-J", "x", "run.sh"], ["11", "12"]) == @golden.kill_local
    assert JobKill.kill_argv(["ssh", "-o", "BatchMode=yes", "login1", "bsub run.sh"], ["11"]) == @golden.kill_ssh
    assert JobKill.status_argv(["bsub", "x"], ["11"]) == @golden.status_local
    assert JobKill.status_argv(["ssh", "login1", "bsub", "x"], ["11", "12"]) == @golden.status_ssh
  end

  test "job watch checks: plain, over ssh, typed template, with outputs" do
    assert watch(%{"kind" => "job", "jobs" => ["123", "124[1-3]"]}) == @golden.watch_plain
    assert watch(%{"kind" => "job", "jobs" => ["123"], "host" => "login1.int.janelia.org"}) == @golden.watch_host
    assert watch(%{"kind" => "lsf_job", "jobs" => ["123"], "host" => "login2"}) == @golden.watch_typed
    assert watch(%{"kind" => "job", "jobs" => ["9"], "outputs" => ["/tmp/a.log"]}) == @golden.watch_outputs
  end

  test "cluster_job is the same template as lsf_job" do
    typed = watch(%{"kind" => "cluster_job", "jobs" => ["123"], "host" => "login2"})
    assert typed == @golden.watch_typed
  end

  test "routes, detached refusal, unknown-key hints and the capture template are unchanged" do
    assert Polianka.Access.routes(%{"job_hosts" => ["login1.int.janelia.org"]}) == @golden.routes
    assert ShellRun.detached(["sh", "-c", "sleep 9 &"], "/tmp") == @golden.detached
    assert Polianka.Tools.Hub.AccessDelta.unknown_routes(["bsub"]) == @golden.unknown
    assert Polianka.Capture.Classifier.template() == @golden.capture_template
  end

  test "tool spec strings that name the scheduler are unchanged" do
    words = ~r/bsub|bjobs|bkill|LSF|lsf|janelia|login\d|cluster|squeue|sbatch/
    assert strings(Polianka.Tools.Defs.specs(), words) == @golden.spec_strings
  end

  # local LSF: a submit with no ssh runs, is killed and is watched on the hub machine itself
  test "a local LSF needs no ssh: submit target, kill, status and watch run locally" do
    assert Polianka.Broker.jobs_target(["bsub", "-q", "short", "run.sh"]) == {"local", "bsub"}
    assert JobKill.host(["bsub", "run.sh"]) == nil
    assert JobKill.kill_argv(["bsub", "run.sh"], ["5"]) == ["bkill", "5"]
    assert JobKill.status_argv(["bsub", "run.sh"], ["5"]) == ["bjobs", "-noheader", "-o", "jobid stat", "5"]
    refute watch(%{"kind" => "job", "jobs" => ["5"]})["check"] =~ "ssh"
  end

  test "the LSF install dir is trusted like a system dir, without dot segments" do
    assert RemoteCommand.prog_name("/misc/lsf/10.1/linux3.10-glibc2.17-x86_64/bin/bsub") == "bsub"
    assert RemoteCommand.prog_name("/misc/lsf/../../home/x/bin/bsub") == "/misc/lsf/../../home/x/bin/bsub"
  end

  test "submit detection, job ids, open states and the submit summary" do
    out = "Job <77> is submitted to queue <short>."
    assert JobKill.submit?(["ssh", "login1", "bsub", "x"])
    assert JobKill.job_ids(out) == ["77"]
    assert Polianka.Scheduler.summary(out) == "job 77 on short"
    assert "RUN" in Polianka.Scheduler.open_states()
  end

  defp strings(m, re) when is_map(m), do: m |> Enum.sort() |> Enum.flat_map(fn {_, v} -> strings(v, re) end)
  defp strings(l, re) when is_list(l), do: Enum.flat_map(l, &strings(&1, re))
  defp strings(b, re) when is_binary(b), do: if(b =~ re, do: [b], else: [])
  defp strings(_, _), do: []
end
