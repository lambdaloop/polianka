defmodule JcodeSupervisor.RecordsTest do
  use ExUnit.Case, async: false

  import JcodeSupervisor.TestHelpers

  alias Exqlite.Sqlite3
  alias JcodeSupervisor.{Outbox, Parent, Records, Schedules, Tasks}
  alias JcodeSupervisor.Records.{Pull, ScheduleReconciler, TaskReconciler}
  alias Polianka.Records.Record

  @moduletag timeout: 60_000

  @me "jcode:supervisor"
  @rust "jcode:ses_a"

  setup do
    root = tmp_root()
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, db: Path.join(root, "records.db"), log: Path.join(root, "fake.log")}
  end

  defp open(ctx), do: Records.open(path: ctx.db, host: "box")

  ## jcode Rust's halves, as supervisor_link_records.rs writes them

  defp rust_task(rec, id, data \\ %{}, writer \\ @rust) do
    sid = String.replace_prefix(writer, "jcode:", "")

    data =
      Map.merge(
        %{
          "session_id" => sid,
          "command" => %{"shell" => "true"},
          "notify" => true,
          "wake" => true,
          "effect_key" => "task:#{id}"
        },
        data
      )

    {:ok, _} =
      Records.write(rec, writer, [
        {:request, "task", id, %{topic: "box", owner: @me, parent: "session_run:#{sid}", data: data, reason: "bash"}}
      ])
  end

  defp rust_cancel(rec, id),
    do: {:ok, _} = Records.write(rec, @rust, [{:advance, "task", id, "cancelled", %{reason: "bg cancel"}}])

  defp rust_sched(rec, id, data) do
    {:ok, _} =
      Records.write(rec, @rust, [{:want, "schedule", id, %{topic: "box", owner: @me, data: data, reason: "schedule"}}])
  end

  defp rust_unsched(rec, id), do: {:ok, _} = Records.write(rec, @rust, [{:end, "schedule", id, "schedule cancel"}])

  defp done_event(id, state, code \\ 0) do
    %{
      "event_id" => "task_done-#{id}",
      "session_id" => "ses_a",
      "kind" => "task_done",
      "wake" => true,
      "payload" => %{"task_id" => id, "state" => state, "exit_code" => code, "duration_ms" => 5, "notify" => true}
    }
  end

  defp sched(id, at_ms) do
    %{
      "session_id" => "ses_a",
      "schedule_id" => id,
      "at" => DateTime.from_unix!(at_ms, :millisecond) |> DateTime.to_iso8601(),
      "task" => "t #{id}",
      "target" => "resume",
      "priority" => "normal"
    }
  end

  defp fired(id), do: Schedules.deliver_body(%{"schedule_id" => id, "session_id" => "ses_a", "at" => "x"})

  defp shell(ctx, id, sh) do
    %{
      "command" => %{"shell" => sh, "cwd" => ctx.root, "env" => %{}},
      "files" => %{"status" => Path.join(ctx.root, "#{id}.json"), "output" => Path.join(ctx.root, "#{id}.out")}
    }
  end

  describe "the store (review 1)" do
    test "a missing store is created at open", ctx do
      rec = open(ctx)
      assert Records.store?(rec) and File.exists?(ctx.db)
      assert Records.granted(rec) == ["records:task", "records:schedule"]
    end

    test "a store that cannot open writes nothing, grants nothing and never raises", ctx do
      File.write!(Path.join(ctx.root, "file"), "")
      rec = Records.open(path: Path.join([ctx.root, "file", "records.db"]), host: "box")
      assert rec.db == nil and not Records.store?(rec)

      assert Records.task_started(rec, "t1", %{}) == {:ok, []}
      assert ^rec = Records.schedule_created(rec, "s1")
      assert ^rec = rec |> Records.task_done(done_event("t1", "completed")) |> Records.schedule_fired(fired("s1"))
      assert ^rec = Records.wake_settled(rec, "task_done-t1", "accepted")
      assert Records.recover(rec) == %{lost: [], schedules: [], wakes: []}
      assert Records.monitor(rec) == {[], %{}}
      assert Records.granted(rec) == []
    end

    test "a stale mode option is ignored", ctx do
      rec = Records.open(path: ctx.db, host: "box", mode: "old")
      assert Records.store?(rec)
    end

    test "a store that breaks under the supervisor never raises", ctx do
      rec = open(ctx)
      rust_task(rec, "t1")
      :ok = Sqlite3.close(rec.db)

      assert Records.get(rec, "task", "t1", "request") == nil
      assert Records.list(rec, kind: "task") == []
      assert Records.last_seq(rec) == 0
      assert {:error, _} = Records.write(rec, @me, [{:advance, "task", "t1", "running", %{}}])
      assert {:ok, []} = Records.task_started(rec, "t1", %{})
      assert ^rec = Records.task_done(rec, done_event("t1", "completed"))
      assert Records.recover(rec) == %{lost: [], schedules: [], wakes: []}
      assert {[], _} = Records.monitor(rec)
    end
  end

  describe "one writer per half (review 2)" do
    test "the supervisor never writes a request or wanted row; it moves the ones jcode Rust wrote", ctx do
      rec = open(ctx)
      Records.task_started(rec, "t0", %{"os_pid" => 1})
      Records.schedule_created(rec, "s0")
      assert Records.get(rec, "task", "t0", "request") == nil
      assert Records.get(rec, "schedule", "s0", "wanted") == nil

      rust_task(rec, "t1")
      rust_sched(rec, "s1", sched("s1", 1_000))
      Records.task_started(rec, "t1", %{"os_pid" => 7, "started_at" => "now"})
      Records.schedule_created(rec, "s1")
      Records.task_done(rec, done_event("t1", "completed"))
      Records.schedule_fired(rec, fired("s1"))

      assert %Record{state: "done", writer: @rust, owner: @me, parent: "session_run:ses_a"} =
               t = Records.get(rec, "task", "t1", "request")

      assert t.data["os_pid"] == 7 and t.data["effect_key"] == "task:t1"
      assert %Record{writer: @rust, version: 1} = Records.get(rec, "schedule", "s1", "wanted")
      assert %Record{state: "fired", writer: @me, seen_version: 1} = Records.get(rec, "schedule", "s1", "seen")

      for r <- Records.list(rec, kind: "wake"), do: assert(r.writer == @me)
    end
  end

  describe "cancel before accept (review 3)" do
    test "a request jcode Rust cancelled before the supervisor accepted it is refused", ctx do
      rec = open(ctx)
      rust_task(rec, "t1")
      rust_cancel(rec, "t1")
      assert {:error, :cancelled, msg} = Records.task_admit(rec, "t1")
      assert msg =~ "cancelled"
      Records.task_started(rec, "t1", %{"os_pid" => 3})
      assert %Record{state: "cancelled", version: 2} = Records.get(rec, "task", "t1", "request")

      rust_task(rec, "t2")
      assert Records.task_admit(rec, "t2") == :ok
      assert Records.task_admit(rec, "t3") == :ok
    end
  end

  describe "tasks (TaskResolves)" do
    test "start then end: request running, then final with its wake in the same transaction", ctx do
      rec = open(ctx)
      rust_task(rec, "t1")
      Records.task_started(rec, "t1", %{"os_pid" => 42, "started_at" => "now"})
      Records.task_started(rec, "t1", %{"os_pid" => 42})
      assert %Record{state: "running", version: 2} = Records.get(rec, "task", "t1", "request")

      Records.task_done(rec, done_event("t1", "completed"))
      t = Records.get(rec, "task", "t1", "request")
      w = Records.get(rec, "wake", "task_done-t1", "request")
      assert t.state == "done" and w.state == "new" and w.parent == "task:t1"
      assert w.seq == t.seq + 1
      assert w.data["effect_key"] == "task_done-t1"

      Records.wake_settled(rec, "task_done-t1", "accepted")
      assert Records.get(rec, "wake", "task_done-t1", "request").state == "done"
    end

    test "final states; a task its sender cancelled only gets its wake", ctx do
      rec = open(ctx)

      for {id, st, want, reason} <- [
            {"a", "cancelled", "cancelled", "cancelled"},
            {"b", "timed_out", "failed", "timed_out"},
            {"c", "failed", "failed", "exit 3"}
          ] do
        rust_task(rec, id)
        Records.task_started(rec, id, %{})
        Records.task_done(rec, done_event(id, st, 3))
        assert %Record{state: ^want, reason: ^reason} = Records.get(rec, "task", id, "request")
      end

      rust_task(rec, "d")
      Records.task_started(rec, "d", %{})
      rust_cancel(rec, "d")
      Records.task_done(rec, done_event("d", "completed"))
      assert %Record{state: "cancelled", reason: "bg cancel"} = Records.get(rec, "task", "d", "request")
      assert %Record{state: "new"} = Records.get(rec, "wake", "task_done-d", "request")
    end

    test "a task running when the VM died is lost on recovery, with a wake; recovery is once", ctx do
      rec = open(ctx)
      for id <- ~w(t1 t2), do: {rust_task(rec, id), Records.task_started(rec, id, %{})}
      Records.task_done(rec, done_event("t2", "completed"))
      Records.wake_settled(rec, "task_done-t2", "accepted")
      Records.close(rec)

      rec = open(ctx)
      assert %{lost: [ev], schedules: [], wakes: []} = Records.recover(rec)
      assert ev["event_id"] == "task_done-t1" and ev["payload"]["state"] == "failed" and ev["wake"] == true
      assert %Record{state: "failed", reason: "lost"} = Records.get(rec, "task", "t1", "request")
      assert %{lost: [], wakes: [%{"event_id" => "task_done-t1"}]} = Records.recover(rec)
    end

    test "session close cancels the session's requests not yet running (ChildStopsFirst)", ctx do
      rec = open(ctx)
      rust_task(rec, "t1")
      rust_task(rec, "t2")
      rust_task(rec, "t3", %{}, "jcode:ses_b")
      Records.task_started(rec, "t2", %{})
      assert Records.sessions_closed(rec, ["ses_a"]) == ["t1"]
      assert Records.get(rec, "task", "t1", "request").state == "cancelled"
      assert Records.get(rec, "task", "t2", "request").state == "running"
      assert Records.get(rec, "task", "t3", "request").state == "new"
    end
  end

  describe "schedules (ScheduleFires)" do
    test "armed once per version, fire with its wake in one transaction", ctx do
      rec = open(ctx)
      rust_sched(rec, "s1", sched("s1", 1_000))
      Records.schedule_created(rec, "s1")
      seq = Records.get(rec, "schedule", "s1", "seen").seq
      Records.schedule_created(rec, "s1")
      assert %Record{state: "armed", seen_version: 1, seq: ^seq} = Records.get(rec, "schedule", "s1", "seen")

      Records.schedule_fired(rec, fired("s1"))
      s = Records.get(rec, "schedule", "s1", "seen")
      wake = Records.get(rec, "wake", "schedule_fired-s1", "request")
      assert s.state == "fired" and s.seen_version == 1
      assert wake.parent == "schedule:s1" and wake.seq == s.seq + 1
    end

    test "an ended schedule is seen gone", ctx do
      rec = open(ctx)
      rust_sched(rec, "s1", sched("s1", 1_000))
      Records.schedule_created(rec, "s1")
      rust_unsched(rec, "s1")
      Records.schedule_cancelled(rec, "s1")
      Records.schedule_cancelled(rec, "nope")
      assert %Record{state: "ending", version: 2} = Records.get(rec, "schedule", "s1", "wanted")
      assert %Record{state: "gone", seen_version: 2} = Records.get(rec, "schedule", "s1", "seen")
    end

    test "recovery re-arms unfired schedules only and replays unacked fire wakes", ctx do
      rec = open(ctx)
      for id <- ~w(s1 s2 s3), do: {rust_sched(rec, id, sched(id, 1_000)), Records.schedule_created(rec, id)}
      Records.schedule_fired(rec, fired("s2"))
      rust_unsched(rec, "s3")
      Records.schedule_cancelled(rec, "s3")
      Records.close(rec)

      rec = open(ctx)

      assert %{lost: [], schedules: [%{"schedule_id" => "s1"}], wakes: [%{"event_id" => "schedule_fired-s2"}]} =
               Records.recover(rec)
    end
  end

  describe "fires and retention (review r2 5, 6)" do
    test "a fire of a schedule no longer wanted active is dropped", ctx do
      rec = open(ctx)
      rust_sched(rec, "s1", sched("s1", 1_000))
      Records.schedule_created(rec, "s1")
      rust_unsched(rec, "s1")

      refute Records.fire_wanted?(rec, fired("s1"))
      assert ^rec = Records.schedule_fired(rec, fired("s1"))
      assert Records.get(rec, "wake", "schedule_fired-s1", "request") == nil
      assert %Record{state: "armed"} = Records.get(rec, "schedule", "s1", "seen")
      assert Records.fire_wanted?(rec, fired("nope"))
    end

    test "prune removes finished rows past retention and forgets them in the monitor", ctx do
      rec = open(ctx)
      rust_task(rec, "t1")
      Records.task_started(rec, "t1", %{})
      Records.task_done(rec, done_event("t1", "completed"))
      Records.wake_settled(rec, "task_done-t1", "accepted")
      rust_task(rec, "t2")
      Records.task_started(rec, "t2", %{})
      rust_sched(rec, "s1", sched("s1", 1_000))
      Records.schedule_created(rec, "s1")
      :ok = Sqlite3.execute(rec.db, "UPDATE records SET state = 'ended' WHERE id = 's1' AND half = 'wanted'")
      {[], m} = Records.monitor(rec)

      now = System.system_time(:millisecond)
      assert {0, ^m} = Records.prune(rec, m, now)
      assert {4, m} = Records.prune(rec, m, now + 31 * 86_400_000)
      assert Records.get(rec, "task", "t1", "request") == nil
      assert Records.get(rec, "wake", "task_done-t1", "request") == nil
      assert Records.get(rec, "schedule", "s1", "seen") == nil
      assert %Record{state: "running"} = Records.get(rec, "task", "t2", "request")
      assert {[], _} = Records.monitor(rec, m)
      assert {0, %{}} = Records.prune(open(ctx), %{}, now + 31 * 86_400_000)
    end
  end

  describe "rows jcode Rust wrote are checked on pull" do
    test "check_row: the Rust writer must be the session, the owner the supervisor, a task needs a command", ctx do
      rec = open(ctx)
      rust_task(rec, "ok")
      rust_task(rec, "nocmd", %{"command" => nil})
      rust_task(rec, "other", %{"session_id" => "ses_b"})
      rust_task(rec, "evil")
      :ok = Sqlite3.execute(rec.db, "UPDATE records SET writer = 'node:evil' WHERE id = 'evil'")

      assert Records.check_row(rec, Records.get(rec, "task", "ok", "request")) == :ok
      assert {:error, :no_command} = Records.check_row(rec, Records.get(rec, "task", "nocmd", "request"))
      assert {:error, :wrong_session} = Records.check_row(rec, Records.get(rec, "task", "other", "request"))
      assert {:error, _} = Records.check_row(rec, Records.get(rec, "task", "evil", "request"))

      rust_sched(rec, "s1", sched("s9", 1_000))
      assert {:error, :wrong_id} = Records.check_row(rec, Records.get(rec, "schedule", "s1", "wanted"))
    end

    test "a request under an ending parent is cancelled", ctx do
      rec = open(ctx)

      {:ok, _} =
        Records.write(rec, "session:ses_a", [
          {:want, "session_run", "ses_a", %{topic: "box", owner: "node:box", data: %{}}}
        ])

      {:ok, _} = Records.write(rec, "session:ses_a", [{:end, "session_run", "ses_a", "closed"}])
      rust_task(rec, "t1")
      assert Records.get(rec, "task", "t1", "request").state == "cancelled"
      # jcode Rust's writer does not run the contract's rules: a `new` row under an ending parent is caught here.
      :ok = Sqlite3.execute(rec.db, "UPDATE records SET state = 'new' WHERE id = 't1'")
      assert {:cancelled, _} = Records.check_row(rec, Records.get(rec, "task", "t1", "request"))
    end
  end

  ## Reconcilers: the contract kit's cases (test/support/reconciler_kit.ex in polianka), on the real servers

  describe "reconcilers (kit)" do
    setup ctx do
      {:ok, tasks} = Tasks.start_link(owner: self())
      {:ok, schedules} = Schedules.start_link(owner: self())

      on_exit(fn ->
        for p <- [tasks, schedules], Process.alive?(p), do: Process.exit(p, :kill)
      end)

      Map.merge(ctx, %{servers: %{tasks: tasks, schedules: schedules}, rec: open(ctx)})
    end

    test "a pull starts requested tasks and arms wanted schedules; replay is idempotent", ctx do
      rust_task(ctx.rec, "t1", shell(ctx, "t1", "sleep 30"))
      rust_sched(ctx.rec, "s1", sched("s1", System.system_time(:millisecond) + 60_000))

      {cursor, results} = Pull.run(ctx.rec, nil, ctx.servers)
      assert Enum.sort(results) == [{"schedule", "s1", :armed}, {"task", "t1", :started}]
      assert %Record{state: "running", data: %{"os_pid" => pid}} = Records.get(ctx.rec, "task", "t1", "request")
      assert is_integer(pid)
      assert [%{"schedule_id" => "s1"}] = Schedules.list(ctx.servers.schedules, %{})

      # Replayed from scratch (a restart) nothing runs twice. From the cursor only the supervisor's own moves come
      # back once (unchanged), then nothing is left.
      {_, again} = Pull.run(ctx.rec, nil, ctx.servers)
      assert Enum.sort(again) == [{"schedule", "s1", :unchanged}, {"task", "t1", :unchanged}]
      assert [_] = Tasks.list(ctx.servers.tasks, %{"state" => "running"})
      {cursor, own} = Pull.run(ctx.rec, cursor, ctx.servers)
      assert Enum.all?(own, &match?({_, _, :unchanged}, &1))
      assert {^cursor, []} = Pull.run(ctx.rec, cursor, ctx.servers)
    end

    test "changed rows first: after the start scan a pull reads only what changed since the cursor", ctx do
      rust_task(ctx.rec, "t1", shell(ctx, "t1", "sleep 30"))
      {cursor, [_]} = Pull.run(ctx.rec, nil, ctx.servers)

      rust_task(ctx.rec, "t2", shell(ctx, "t2", "true"))
      rust_cancel(ctx.rec, "t1")
      {cursor2, results} = Pull.run(ctx.rec, cursor, ctx.servers)
      assert results == [{"task", "t2", :started}, {"task", "t1", :killing}]
      assert cursor2 > cursor
      assert_receive {:tasks, {:done, %{"payload" => %{"task_id" => "t1", "state" => "cancelled"}}}}, 5_000
    end

    test "quarantine: an invalid row is failed with the reason and the pull goes on", ctx do
      rust_task(ctx.rec, "bad", %{"command" => nil})
      rust_task(ctx.rec, "good", shell(ctx, "good", "true"))
      rust_sched(ctx.rec, "s1", sched("s9", 1_000))

      {_, results} = Pull.run(ctx.rec, nil, ctx.servers)
      assert {"task", "bad", :invalid} in results and {"task", "good", :started} in results
      assert {"schedule", "s1", :invalid} in results
      assert %Record{state: "failed", reason: "invalid: :no_command"} = Records.get(ctx.rec, "task", "bad", "request")
      assert %Record{state: "error", reason: "invalid: :wrong_id"} = Records.get(ctx.rec, "schedule", "s1", "seen")

      # Quarantined: not retried until the row changes.
      {_, again} = Pull.run(ctx.rec, nil, ctx.servers)
      refute {"schedule", "s1", :invalid} in again
    end

    test "a crash mid-reconcile leaves a reason and the next row still runs", ctx do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, _, _, _}
      rust_task(ctx.rec, "t1")
      rust_sched(ctx.rec, "s1", sched("s1", System.system_time(:millisecond) + 60_000))

      assert TaskReconciler.reconcile(ctx.rec, dead, Records.get(ctx.rec, "task", "t1", "request")) == :crashed
      assert %Record{state: "failed", reason: "crashed: " <> _} = Records.get(ctx.rec, "task", "t1", "request")

      assert ScheduleReconciler.reconcile(ctx.rec, dead, Records.get(ctx.rec, "schedule", "s1", "wanted")) == :crashed
      assert %Record{state: "error", reason: "crashed: " <> _} = Records.get(ctx.rec, "schedule", "s1", "seen")

      # A new version of the wanted row is tried again.
      rust_sched(ctx.rec, "s1", sched("s1", System.system_time(:millisecond) + 61_000))
      assert {_, [{"schedule", "s1", :armed}]} = Pull.run(ctx.rec, nil, ctx.servers)
    end

    test "an ending schedule is cancelled and seen gone; a row for another owner is skipped", ctx do
      rust_sched(ctx.rec, "s1", sched("s1", System.system_time(:millisecond) + 60_000))
      {cursor, _} = Pull.run(ctx.rec, nil, ctx.servers)
      rust_unsched(ctx.rec, "s1")
      assert {_, [{"schedule", "s1", :gone}]} = Pull.run(ctx.rec, cursor, ctx.servers)
      assert Schedules.list(ctx.servers.schedules, %{}) == []

      other = %Record{kind: "task", half: "request", id: "x", owner: "node:box", state: "new"}
      assert TaskReconciler.reconcile(ctx.rec, ctx.servers.tasks, other) == :skip
    end

    test "a row the reconciler could not settle holds the cursor and is read again (review r2 2)", ctx do
      {:ok, []} = Tasks.kill_all(ctx.servers.tasks)
      rust_task(ctx.rec, "t1", shell(ctx, "t1", "true"))
      rust_task(ctx.rec, "t2", shell(ctx, "t2", "true"))

      {cursor, results} = Pull.run(ctx.rec, nil, ctx.servers)
      assert results == [{"task", "t1", :pending}, {"task", "t2", :pending}]
      assert %Record{state: "new"} = Records.get(ctx.rec, "task", "t1", "request")
      # Held just before the first unsettled row: both are read again, not lost behind the cursor.
      assert {^cursor, ^results} = Pull.run(ctx.rec, cursor, ctx.servers)
    end

    test "the sweep re-reads open rows a pull missed (review r2 2)", ctx do
      rust_task(ctx.rec, "t1", shell(ctx, "t1", "true"))
      now = System.monotonic_time(:millisecond)
      past = {Records.last_seq(ctx.rec), now + Pull.sweep_ms()}

      assert {^past, []} = Pull.run(ctx.rec, past, ctx.servers, now)
      assert {_, [{"task", "t1", :started}]} = Pull.run(ctx.rec, past, ctx.servers, now + Pull.sweep_ms())
    end

    test "nothing is pulled without a store", ctx do
      File.write!(Path.join(ctx.root, "file"), "")
      rec = Records.open(path: Path.join([ctx.root, "file", "records.db"]), host: "box")
      assert Pull.run(rec, nil, ctx.servers) == {nil, []}
    end
  end

  describe "monitors (must stay at zero)" do
    test "a normal flow has none; each broken rule is reported", ctx do
      rec = open(ctx)
      rust_task(rec, "t1")
      Records.task_started(rec, "t1", %{})
      Records.task_done(rec, done_event("t1", "completed"))
      rust_sched(rec, "s1", sched("s1", 1_000))
      Records.schedule_created(rec, "s1")
      assert {[], finals} = Records.monitor(rec)
      assert {[], ^finals} = Records.monitor(rec, finals)

      # Raw edits bump the seq as the writers do (the monitor reads by cursor).
      for set <- [
            "seen_version = 9 WHERE kind = 'schedule' AND half = 'seen'",
            "state = 'failed' WHERE id = 't1' AND half = 'request'"
          ] do
        :ok = Sqlite3.execute(rec.db, "UPDATE records_seq SET seq = seq + 1")
        :ok = Sqlite3.execute(rec.db, "UPDATE records SET seq = (SELECT seq FROM records_seq), " <> set)
      end

      rust_task(rec, "t2", %{"effect_key" => "task:t1"})
      rust_task(rec, "t3")
      :ok = Sqlite3.execute(rec.db, "UPDATE records SET deadline_ms = 1, reason = NULL WHERE id = 't3'")

      {v, _} = Records.monitor(rec, finals)

      assert Enum.sort(v) ==
               Enum.sort([
                 {:seen_ahead, "schedule", "s1"},
                 {:final_changed, "task", "t1"},
                 {:effect_key_twice, "task:t1"},
                 {:past_deadline, "task", "t3"}
               ])
    end
  end

  ## Through the parent (fake Rust over the socket)

  defp start(ctx, fake_args, records) do
    test = self()

    {:ok, pid} =
      Parent.start(
        binary: fake(),
        args: ["--log", ctx.log | fake_args],
        root: ctx.root,
        outbox: Path.join(ctx.root, "outbox.jsonl"),
        records: Keyword.merge([host: "box", path: ctx.db], records),
        heartbeat_ms: 100,
        hello_timeout_ms: 2_000,
        grace_ms: 300,
        host_sock: nil,
        halt: fn code -> send(test, {:halted, code}) end,
        notify: test
      )

    {pid, Process.monitor(pid)}
  end

  defp script(ctx, steps, caps \\ Records.caps()) do
    path = Path.join(ctx.root, "script-#{System.unique_integer([:positive])}.json")
    File.write!(path, JSON.encode!(steps))
    ["--mode", "script", "--mode2", "script", "--script", path, "--caps", Enum.join(caps, ",")]
  end

  defp shutdown, do: [["call", "server.shutdown", %{"reason" => "user_quit"}], ["exit", 0]]

  defp stopped(pid, ref) do
    assert_receive {:halted, 0}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
  end

  defp responses(ctx, type), do: for(%{"event" => "res", "type" => ^type, "frame" => f} <- read_log(ctx.log), do: f)

  test "rows jcode Rust wrote run from the start scan and from a hint; no socket task.start", ctx do
    rec = open(ctx)
    rust_task(rec, "t1", shell(ctx, "t1", "true"))
    rust_sched(rec, "s1", sched("s1", System.system_time(:millisecond) + 500))
    hint = Path.join(ctx.root, "hint")

    args =
      script(ctx, %{
        "1" => [
          ["wait_deliver_total", 2],
          ["wait_file", hint],
          ["call", "records.hint", %{"kind" => "task", "id" => "t2"}],
          ["wait_deliver_total", 3]
          | shutdown()
        ]
      })

    {pid, ref} = start(ctx, args, [])
    assert_receive {:jcode_supervisor, {:records_pulled, first}}, 5_000
    assert {"task", "t1", :started} in first and {"schedule", "s1", :armed} in first
    assert_receive {:jcode_supervisor, {:delivered, "task_done-t1", "accepted"}}, 5_000
    assert_receive {:jcode_supervisor, {:delivered, "schedule_fired-s1", "accepted"}}, 5_000

    rust_task(rec, "t2", shell(ctx, "t2", "true"))
    File.write!(hint, "")
    # Well inside the 5 s timer: the hint pulled it.
    assert_receive {:jcode_supervisor, {:records_pulled, [{"task", "t2", :started}]}}, 2_000
    assert_receive {:jcode_supervisor, {:delivered, "task_done-t2", "accepted"}}, 5_000
    stopped(pid, ref)
    refute_received {:jcode_supervisor, {:records_monitor, _}}

    assert [%{"ok" => true}] = responses(ctx, "records.hint")
    assert [%{"body" => %{"granted" => ["records:task", "records:schedule"]}}] = responses(ctx, "hello")
    assert Records.get(rec, "task", "t1", "request").state == "done"
    assert Records.get(rec, "task", "t2", "request").state == "done"
    assert Records.get(rec, "schedule", "s1", "seen").state == "fired"

    for id <- ~w(task_done-t1 task_done-t2 schedule_fired-s1),
        do: assert(Records.get(rec, "wake", id, "request").state == "done")
  end

  test "an older peer without the records caps: socket task.start still runs, cancel-before-accept is refused", ctx do
    rec = open(ctx)
    rust_task(rec, "t1", shell(ctx, "t1", "true"))
    rust_cancel(rec, "t1")
    body = fn id -> Map.merge(Records.get(rec, "task", id, "request").data, %{"task_id" => id}) end

    t2 =
      Map.merge(shell(ctx, "t2", "true"), %{
        "session_id" => "ses_a",
        "task_id" => "t2",
        "notify" => true,
        "wake" => true
      })

    args =
      script(
        ctx,
        %{
          "1" => [
            ["call", "task.start", body.("t1")],
            ["call", "task.start", t2],
            ["wait_deliver", 1] | shutdown()
          ]
        },
        []
      )

    {pid, ref} = start(ctx, args, [])
    assert_receive {:jcode_supervisor, {:delivered, "task_done-t2", "accepted"}}, 5_000
    stopped(pid, ref)

    assert [%{"ok" => false}, %{"ok" => true}] = responses(ctx, "task.start")
    # The grant follows the store, not the peer's caps: the peer ignores what it did not ask for.
    assert [%{"body" => %{"granted" => ["records:task", "records:schedule"]}}] = responses(ctx, "hello")
    refute File.exists?(Path.join(ctx.root, "t1.json"))
    assert %Record{state: "cancelled", version: 2} = Records.get(rec, "task", "t1", "request")
    assert Records.get(rec, "task", "t2", "request") == nil
  end

  test "session close: its tasks stop before it closes (ChildStopsFirst, CloseStopsAll)", ctx do
    rec = open(ctx)
    rust_task(rec, "t1", shell(ctx, "t1", "sleep 30"))
    go = Path.join(ctx.root, "go")

    args =
      script(ctx, %{
        "1" => [
          ["call", "session.open", %{"session_id" => "ses_a", "cwd" => ctx.root}],
          ["wait_file", go],
          ["call", "session.close", %{"session_id" => "ses_a", "reason" => "closed"}],
          ["pause", 1_000]
          | shutdown()
        ]
      })

    {pid, ref} = start(ctx, args, [])
    assert_receive {:jcode_supervisor, {:records_pulled, [{"task", "t1", :started}]}}, 5_000
    rust_task(rec, "t2", shell(ctx, "t2", "true"))
    File.write!(go, "")
    stopped(pid, ref)
    refute_received {:jcode_supervisor, {:records_monitor, _}}

    assert Records.get(rec, "task", "t1", "request").state == "cancelled"
    assert Records.get(rec, "task", "t2", "request").state == "cancelled"

    assert Records.list(rec,
             kind: "task",
             half: "request",
             parent: "session_run:ses_a",
             states: ~w(new accepted running)
           ) == []
  end

  # issues.md research row "Nudge check now" (wake lost when a job dies) and issue 7 (lost wakes): a task that
  # dies with the supervisor VM never reports on the old path; the session waits until someone nudges it.
  test "issues regression: a task lost with the VM is delivered as failed", ctx do
    rec = open(ctx)
    rust_task(rec, "gone")
    Records.task_started(rec, "gone", %{"os_pid" => 1})
    Records.close(rec)

    {pid, ref} = start(ctx, script(ctx, %{"1" => [["wait_deliver", 1] | shutdown()]}), [])
    assert_receive {:jcode_supervisor, {:delivered, "task_done-gone", "accepted"}}, 5_000
    stopped(pid, ref)

    [deliver] = for %{"event" => "deliver", "frame" => f} <- read_log(ctx.log), do: f
    assert deliver["body"]["payload"]["state"] == "failed"
    rec = open(ctx)
    assert %Record{state: "failed", reason: "lost"} = Records.get(rec, "task", "gone", "request")
    assert Records.get(rec, "wake", "task_done-gone", "request").state == "done"
    assert Outbox.load(Path.join(ctx.root, "outbox.jsonl")).events == []
  end

  describe "interop with jcode Rust" do
    # The halves jcode Rust owns, as its `interop_fixture` test (supervisor_link_records.rs) writes them, read back
    # through the Elixir side. By default from the committed dump `test/fixtures/rust_interop.sql` (no cargo, no
    # network; regenerate it as its header says); `JCODE_RECORDS_INTEROP_DB=<db>` reads a fresh Rust write instead.
    test "Rust-written halves parse, pass the checks and are run by the reconcilers", ctx do
      case System.get_env("JCODE_RECORDS_INTEROP_DB") do
        nil ->
          {:ok, db} = Exqlite.Sqlite3.open(ctx.db)
          :ok = Exqlite.Sqlite3.execute(db, File.read!(Path.expand("../fixtures/rust_interop.sql", __DIR__)))
          :ok = Exqlite.Sqlite3.close(db)

        src ->
          assert File.exists?(src), "JCODE_RECORDS_INTEROP_DB names no file: #{src}"
          File.cp!(src, ctx.db)
      end

      rec = open(ctx)

      for r <- Records.list(rec, []), do: assert({:ok, _} = Record.validate(r))

      t1 = Records.get(rec, "task", "t1", "request")
      assert {t1.state, t1.writer, t1.owner, t1.parent} == {"new", "jcode:s1", @me, "session_run:s1"}
      assert t1.data["effect_key"] == "task:t1"
      assert Records.check_row(rec, t1) == :ok

      t2 = Records.get(rec, "task", "t2", "request")
      assert {t2.state, t2.writer} == {"cancelled", "jcode:s1"}
      assert {:error, :cancelled, _} = Records.task_admit(rec, "t2")

      c1 = Records.get(rec, "schedule", "c1", "wanted")
      assert {c1.state, c1.version, c1.writer} == {"active", 1, "jcode:s1"}
      assert Records.check_row(rec, c1) == :ok
      assert %Record{state: "ending"} = Records.get(rec, "schedule", "c2", "wanted")

      {:ok, tasks} = Tasks.start_link(owner: self())
      {:ok, schedules} = Schedules.start_link(owner: self())
      {_, results} = Pull.run(rec, nil, %{tasks: tasks, schedules: schedules})
      assert {"task", "t1", :started} in results and {"schedule", "c1", :armed} in results
      assert {"schedule", "c2", :gone} in results
      Records.close(rec)
    end
  end
end
