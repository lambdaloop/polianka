defmodule Polianka.Broker.JobsTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker
  alias Polianka.Broker.JobKill
  alias Polianka.Broker.JobsCap

  @moduletag :tmp_dir

  setup ctx do
    me = self()
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"broker_jobs_#{System.unique_integer([:positive])}"
    work = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "work") |> tap(&File.mkdir_p!/1))

    exec = fn _argv, opts ->
      opts.on_output.("Job <77> is submitted to queue <short>.\n")
      %{code: 0}
    end

    {:ok, pid} =
      Broker.start_link(
        name: name,
        data_dir: Path.join(ctx.tmp_dir, "data"),
        writable_roots: [ctx.tmp_dir],
        deliver: fn s, r -> send(me, {:delivered, s, r}) end,
        exec: exec
      )

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    %{b: name, work: work}
  end

  defp submit(b, work, session) do
    Broker.request(b, session, %{
      argv: ["bsub", "-q", "short", "sleep", "1"],
      cwd: work,
      class: "jobs",
      topic: "t1"
    })
  end

  defp submitted(b, work, session \\ "s") do
    {:ask, %{"id" => id}} = submit(b, work, session)
    Broker.approve(b, id, "manager")
    assert_receive {:delivered, ^session, %{id: ^id, exit: 0}}, 5000
    id
  end

  test "job ids are read from bsub output and listed per session and topic", %{b: b, work: w} do
    id = submitted(b, w)
    assert [%{"id" => ^id, "job_ids" => ["77"]}] = Broker.jobs(b, {:session, "s"})
    assert [%{"id" => ^id}] = Broker.jobs(b, {:topic, "t1"})
    assert Broker.jobs(b, {:session, "other"}) == []
  end

  test "closing the session leaves its cluster jobs open and counted against the total cap", %{b: b, work: w} do
    id = submitted(b, w)
    # a close does not call JobKill: the record stays open and still lists the session's job
    assert [%{"id" => ^id, "job_ids" => ["77"]} = rec] = Broker.jobs(b, {:session, "s"})
    refute Map.get(rec, "jobs_ended")
    # a reopened session submitting again on the same topic is refused by the total cap
    req = %{"class" => "jobs", "argv" => ["bsub", "x"], "topic" => "t1"}
    assert {:error, msg} = JobsCap.check(req, broker: b, max_total: 1)
    assert msg =~ "refused"
  end

  test "an explicit kill bkills the session's open jobs once", %{b: b, work: w} do
    submitted(b, w)
    me = self()

    runner = fn argv ->
      send(me, {:ran, argv})
      {"", 0}
    end

    assert JobKill.session_closed("s", broker: b, runner: runner) == ["77"]
    assert_received {:ran, ["bkill", "77"]}
    assert JobKill.session_closed("s", broker: b, runner: runner) == []
  end

  test "a failing bkill leaves the jobs open for the next explicit kill", %{b: b, work: w} do
    submitted(b, w)
    assert JobKill.session_closed("s", broker: b, runner: fn _ -> {"cluster down", 255} end) == []
    assert JobKill.session_closed("s", broker: b, runner: fn _ -> {"", 0} end) == ["77"]
  end

  test "a job submitted over ssh is killed over ssh" do
    assert JobKill.kill_argv(["ssh", "-q", "login1", "bsub", "x"], ["1", "2"]) == ["ssh", "login1", "bkill", "1", "2"]
    assert JobKill.kill_argv(["bsub", "x"], ["1"]) == ["bkill", "1"]
  end

  test "the total cap refuses a further submit", %{b: b, work: w} do
    submitted(b, w)
    req = %{"class" => "jobs", "argv" => ["bsub", "x"], "topic" => "t1"}
    assert {:error, msg} = JobsCap.check(req, broker: b, max_total: 1)
    assert msg =~ "refused"
    assert msg =~ "broker_jobs_max_total"
    assert :ok = JobsCap.check(req, broker: b, max_total: 2, runner: fn _ -> {"77 RUN\n", 0} end)
    assert :ok = JobsCap.check(Map.put(req, "topic", "t2"), broker: b, max_total: 1)
  end

  test "the running cap counts what the cluster still lists, and finished jobs free the slot", %{b: b, work: w} do
    submitted(b, w)
    id = hd(Broker.jobs(b, {:topic, "t1"}))["id"]

    running = fn _argv -> {"77 RUN\n", 0} end
    done = fn _argv -> {"77 DONE\n", 0} end
    req = %{"class" => "jobs", "argv" => ["bsub", "x"], "topic" => "t1"}

    assert {:error, msg} = JobsCap.check(req, broker: b, runner: running, max_running: 1)
    assert msg =~ "pending or running"
    assert :ok = JobsCap.check(req, broker: b, runner: done, max_running: 1)
    assert [%{"id" => ^id, "jobs_ended" => true}] = Broker.jobs(b, {:topic, "t1"})
  end

  test "an unreachable cluster counts the jobs as open", %{b: b, work: w} do
    submitted(b, w)
    req = %{"class" => "jobs", "argv" => ["bsub", "x"], "topic" => "t1"}
    assert {:error, _} = JobsCap.check(req, broker: b, runner: fn _ -> {"timed out", 1} end, max_running: 1)
  end

  test "other jobs commands are not capped", %{b: b} do
    req = %{"class" => "jobs", "argv" => ["bjobs"], "topic" => "t1"}
    assert :ok = JobsCap.check(req, broker: b, max_total: 1, max_running: 1)
  end

  test "the default runner reports a missing program instead of crashing" do
    assert {_msg, 1} = JobKill.run(["no-such-program-polianka-xyz", "1"])
  end
end
