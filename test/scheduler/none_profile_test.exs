defmodule Polianka.Scheduler.NoneProfileTest do
  # job_scheduler = "none" (the default of a fresh install): no job commands, no job watches, no job caps
  use ExUnit.Case, async: false
  alias Polianka.Broker.{JobKill, JobsCap}
  alias Polianka.{Config, Scheduler}
  alias Polianka.Watches.Core

  setup do
    Config.put_test(:job_scheduler, "none")
    Config.put_test(:job_host_example, "")
  end

  test "the schema default is none and an unknown value reads as none" do
    assert Polianka.Config.Schema.get(:job_scheduler).default == "none"
    Config.put_test(:job_scheduler, "pbs")
    assert Scheduler.name() == "none"
    refute Scheduler.enabled?()
  end

  test "a bare job host grants nothing; explicit host: program entries and * still work" do
    assert Polianka.Access.job_patterns(%{"job_hosts" => ["login1", "h2: python", "*"]}) == ["h2: python", "*"]
  end

  test "no submit, no job ids, no kill or status command, no trusted LSF dir" do
    refute JobKill.submit?(["bsub", "run.sh"])
    assert JobKill.job_ids("Job <77> is submitted to queue <short>.") == []
    assert JobKill.kill_argv(["ssh", "h", "bsub", "x"], ["1"]) == nil
    assert JobKill.status_argv(["bsub", "x"], ["1"]) == nil
    assert Polianka.Broker.RemoteCommand.prog_name("/misc/lsf/10.1/x/bin/bsub") == "/misc/lsf/10.1/x/bin/bsub"
    assert Scheduler.summary("Job <77> is submitted to queue <short>.") == nil
  end

  test "a kind job watch, its templates and a training run are refused" do
    for s <- [
          %{"kind" => "job", "jobs" => ["1"]},
          %{"kind" => "lsf_job", "jobs" => ["1"]},
          %{"kind" => "cluster_job", "jobs" => ["1"]},
          %{"kind" => "training_run", "jobs" => ["1"], "log" => "/tmp/x.log"}
        ] do
      assert_raise ArgumentError, ~r/no job scheduler configured/, fn ->
        Core.normalize(Map.merge(%{"name" => "j", "wake" => "w"}, s))
      end
    end
  end

  test "other watch kinds still work" do
    assert %{"kind" => "timer"} = Core.normalize(%{"name" => "t", "wake" => "w", "kind" => "timer", "in" => "5m"})
  end

  test "an old job record is never killed and still counts against the cap (no runner call)" do
    runner = fn _ -> flunk("no command runs without a scheduler") end
    assert JobKill.run_with(runner, nil) == {Scheduler.none_message(), 1}
    # a bsub request is not a submit under none, so the cap never asks the broker or a cluster
    req = %{"class" => "jobs", "argv" => ["bsub", "x"], "topic" => "t1"}
    assert JobsCap.check(req, broker: :no_such_broker, runner: runner, max_total: 1, max_running: 1) == :ok
  end

  test "the grant family is empty: a bsub grant does not cover bkill" do
    assert Scheduler.family() == []
    assert Scheduler.read() == []
  end
end
