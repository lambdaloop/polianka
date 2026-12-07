defmodule JcodeSupervisor.RecordsReplayTest do
  @moduledoc """
  Gate 3 for lane F: model traces replayed against the supervisor's records.

  `test/fixtures/f_traces.json` is made by `test/fixtures/gen_f_traces.py` from the proposed design of
  dev/sessions/records-build/quint/recs.qnt (1000 traces per scenario that runs tasks, schedules, a child or a
  close). Each trace keeps only the task, schedule, child and close state and is labelled with the model events
  that changed it. Every event runs through `JcodeSupervisor.Records` on a fresh store the way the two sides do
  it (jcode Rust writes the request or wanted row as `jcode:<session>`, the supervisor writes the owner's half)
  and, after each step, the store must read as the model says and the spec's monitors must stay at zero.

  The model's properties are checked on the store at every step:

    * ChildRuns: the session's child (a task request whose parent is `session_run:ses_a`) is `running` exactly
      when the model's child runs.
    * ChildStopsFirst: a close finishes only after the child stopped: once closed, every child request is final
      and its end was reported (a cancelled request whose process still runs does not count).
    * CloseStopsAll: once it is closed, no task request of the session is open.

  The model's task is not tied to the closing session, so it runs under its own session (`ses_t`).

  `Polianka.Test.QuintReplay` needs `Polianka.Records.Store`, which this project does not build, so the loop is
  here; it reads the same ITF state keys.
  """
  use ExUnit.Case, async: true

  import JcodeSupervisor.TestHelpers

  alias JcodeSupervisor.{Records, Schedules}

  @fixture Path.expand("../fixtures/f_traces.json", __DIR__)
  @external_resource @fixture

  @task "t1"
  @sched "c1"
  @sid "ses_a"
  @rust "jcode:ses_a"
  @task_sid "ses_t"
  @open ~w(new accepted running)

  setup do
    root = tmp_root()
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "every model trace replays against the records with zero mismatches", ctx do
    %{"per_scenario" => per, "traces" => traces} = @fixture |> File.read!() |> JSON.decode!()
    assert per >= 1000

    by_scen = Enum.group_by(traces, & &1["scenario"], & &1["count"])
    assert Enum.all?(by_scen, fn {_, counts} -> Enum.sum(counts) == per end)

    # The fixture must exercise every lane F event the proposed design can take.
    labels =
      for t <- traces, s <- t["states"], l <- String.split(s["mbt::actionTaken"], "+"), into: MapSet.new(), do: l

    need = ~w(taskStart taskDone taskOrphan reap sched fire childWant childRun childStop closing closed)
    assert MapSet.subset?(MapSet.new(need), labels), "missing #{inspect(MapSet.difference(MapSet.new(need), labels))}"

    failures =
      traces
      |> Enum.with_index()
      |> Enum.flat_map(fn {t, i} ->
        case replay(t["states"], Path.join(ctx.root, "r#{i}.db")) do
          :ok -> []
          {:error, why} -> [{t["scenario"], i, why}]
        end
      end)

    assert failures == []
  end

  test "a wrong expectation is caught", ctx do
    states = [st("init", "none", "none"), st("taskStart", "running", "none"), st("taskDone", "running", "none")]

    assert {:error, %{index: 2, expected: %{task: "running"}, actual: %{task: "done"}}} =
             replay(states, Path.join(ctx.root, "bad.db"))
  end

  test "a child left running through a close is caught", ctx do
    states = [
      st("init", "none", "none"),
      st("childWant", "none", "none", %{"childWant" => true}),
      st("childRun", "none", "none", %{"childWant" => true, "child" => true}),
      st("closing", "none", "none", %{"childWant" => true, "child" => true, "ending" => true}),
      # Wrong on purpose: the model never finishes a close with the child alive.
      st("closed", "none", "none", %{"childWant" => true, "child" => true, "ending" => true, "closed" => true})
    ]

    assert {:error, %{index: 4, broken: [{:child_stops_first, ["k1"]} | _]}} =
             replay(states, Path.join(ctx.root, "close.db"))
  end

  defp st(a, t, s, more \\ %{}) do
    Map.merge(
      %{
        "mbt::actionTaken" => a,
        "taskSt" => t,
        "schedSt" => s,
        "memFired" => false,
        "childWant" => false,
        "child" => false,
        "ending" => false,
        "closed" => false
      },
      more
    )
  end

  defp replay(states, db) do
    rec = Records.open(path: db, host: "box", mode: "new")

    try do
      states
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, %{children: 0, ending: false}, %{}}, fn {s, i}, {:ok, sim, finals} ->
        a = s["mbt::actionTaken"]
        sim = a |> String.split("+") |> Enum.reduce(sim, &apply_event(rec, &1, &2))
        expected = project(s)
        actual = observe(rec, sim)
        {violations, finals} = Records.monitor(rec, finals)
        broken = properties(rec, s, sim) ++ violations

        cond do
          expected != actual -> {:halt, {:error, %{index: i, action: a, expected: expected, actual: actual}}}
          broken != [] -> {:halt, {:error, %{index: i, action: a, broken: broken}}}
          true -> {:cont, {:ok, sim, finals}}
        end
      end)
      |> case do
        {:ok, _, _} -> :ok
        err -> err
      end
    after
      Records.close(rec)
    end
  end

  # jcode Rust's half: the request row, written as the session before it hints the supervisor.
  defp rust_task(rec, id, sid \\ @sid) do
    {:ok, _} =
      Records.write(rec, "jcode:#{sid}", [
        {:request, "task", id,
         %{
           topic: "box",
           owner: Records.me(),
           parent: "session_run:#{sid}",
           data: %{"session_id" => sid, "command" => %{"shell" => "true"}, "wake" => true, "effect_key" => "task:#{id}"},
           reason: "bash"
         }}
      ])
  end

  defp done(id, state, sid \\ @sid) do
    %{
      "event_id" => "task_done-#{id}",
      "session_id" => sid,
      "kind" => "task_done",
      "wake" => true,
      "payload" => %{"task_id" => id, "state" => state, "exit_code" => 0}
    }
  end

  defp child(n), do: "k#{n}"

  defp apply_event(_rec, "init", sim), do: sim

  defp apply_event(rec, "taskStart", sim) do
    rust_task(rec, @task, @task_sid)
    Records.task_started(rec, @task, %{"os_pid" => 7})
    sim
  end

  defp apply_event(rec, "taskDone", sim) do
    Records.task_done(rec, done(@task, "completed", @task_sid))
    sim
  end

  # The process is gone (node crash or kill): nothing writes until the supervisor starts again.
  defp apply_event(_rec, "taskOrphan", sim), do: sim

  # A supervisor restart loses every running task, the session's child too. The model keeps the child running (its
  # session still wants it), so the session asks again under a new id and the supervisor starts it.
  defp apply_event(rec, "reap", sim) do
    child_ran = sim.children > 0 and state(Records.get(rec, "task", child(sim.children), "request")) == "running"
    Records.recover(rec)
    if child_ran, do: apply_event(rec, "childRun", sim), else: sim
  end

  defp apply_event(rec, "sched", sim) do
    {:ok, _} =
      Records.write(rec, @rust, [
        {:want, "schedule", @sched,
         %{
           topic: "box",
           owner: Records.me(),
           data: %{"session_id" => @sid, "schedule_id" => @sched, "at" => "x", "task" => "x"},
           reason: "schedule"
         }}
      ])

    Records.schedule_created(rec, @sched)
    sim
  end

  defp apply_event(rec, a, sim) when a in ["fire", "fireMem", "markFired"] do
    Records.schedule_fired(rec, Schedules.deliver_body(%{"schedule_id" => @sched, "session_id" => @sid, "at" => "x"}))
    sim
  end

  # The session's child: Rust asks for it, the supervisor starts it, it ends (or its node restarts and the child is
  # started again under a new id).
  defp apply_event(rec, "childWant", sim) do
    rust_task(rec, child(sim.children + 1))
    %{sim | children: sim.children + 1}
  end

  defp apply_event(rec, "childRun", sim) do
    sim =
      case Records.get(rec, "task", child(sim.children), "request") do
        %{state: s} when s in @open -> sim
        _ -> apply_event(rec, "childWant", sim)
      end

    Records.task_started(rec, child(sim.children), %{"os_pid" => 8})
    sim
  end

  defp apply_event(rec, "childStop", sim) do
    Records.task_done(rec, done(child(sim.children), if(sim.ending, do: "cancelled", else: "completed")))
    sim
  end

  # session.close: what the parent does. Requests not started yet are cancelled at once; a running child is sent
  # TERM and stays running until it exits (the model's childStop), which reports it.
  defp apply_event(rec, "closing", sim) do
    Records.sessions_closed(rec, [@sid])
    %{sim | ending: true}
  end

  defp apply_event(_rec, "closed", sim), do: sim

  defp project(s) do
    %{
      task:
        Map.fetch!(
          %{"none" => nil, "running" => "running", "orphan" => "running", "done" => "done", "lost" => "failed"},
          s["taskSt"]
        ),
      task_wake: s["taskSt"] in ["done", "lost"],
      sched: Map.fetch!(%{"none" => nil, "set" => "armed", "fired" => "fired"}, s["schedSt"]),
      sched_wake: s["schedSt"] == "fired" or s["memFired"],
      child: s["child"]
    }
  end

  defp observe(rec, sim) do
    %{
      task: state(Records.get(rec, "task", @task, "request")),
      task_wake: Records.get(rec, "wake", "task_done-#{@task}", "request") != nil,
      sched: state(Records.get(rec, "schedule", @sched, "seen")),
      sched_wake: Records.get(rec, "wake", "schedule_fired-#{@sched}", "request") != nil,
      child: sim.children > 0 and state(Records.get(rec, "task", child(sim.children), "request")) == "running"
    }
  end

  defp properties(rec, s, sim) do
    open = Records.list(rec, kind: "task", half: "request", parent: "session_run:#{@sid}", states: @open)

    alive =
      for n <- 1..sim.children//1,
          r = Records.get(rec, "task", child(n), "request"),
          r.state in ["accepted", "running"] or
            (r.state == "cancelled" and Records.get(rec, "wake", "task_done-#{r.id}", "request") == nil and
               not String.starts_with?(r.reason || "", "session ")),
          do: r.id

    if(s["closed"] and alive != [], do: [{:child_stops_first, alive}], else: []) ++
      if s["closed"] and open != [], do: [{:close_stops_all, Enum.map(open, & &1.id)}], else: []
  end

  defp state(nil), do: nil
  defp state(r), do: r.state
end
