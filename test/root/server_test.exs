defmodule Polianka.Root.ServerTest do
  use ExUnit.Case, async: false
  alias Polianka.Root.{MgrQueue, Server}
  alias Polianka.Topic.Owner

  setup_all do
    unless Process.whereis(Polianka.Registry), do: start_supervised!({Registry, keys: :unique, name: Polianka.Registry})

    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    :ok
  end

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    dir = Path.join(System.tmp_dir!(), "root-srv-#{System.unique_integer([:positive])}")
    # a command queue is per topic and keeps a hung send running: every test starts with a fresh one
    stop_queue()

    on_exit(fn ->
      stop_queue()
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  defp stop_queue do
    if pid = Polianka.Commands.Queue.whereis("t"),
      do: DynamicSupervisor.terminate_child(Polianka.Commands.QueueSup, pid)
  end

  defp item(key, needs \\ true),
    do: %{"key" => key, "kind" => "report", "needs" => needs, "line" => "#{key} blocked", "item" => %{"name" => key}}

  defp deliver_to(pid),
    do: fn sid, text, how ->
      send(pid, {:delivered, sid, text, how})
      :ok
    end

  defp start(dir, extra) do
    {:ok, pid} =
      Server.start_link(
        Keyword.merge([topic: "t", root_sid: "mgr", dir: dir, sweep_ms: 3_600_000, group_wait_ms: 0], extra)
      )

    Process.unlink(pid)
    pid
  end

  # the save is async: flush the running server first (a killed one is already settled by its restart)
  defp saved(dir) do
    if pid = Server.whereis("t"), do: Server.persist(pid)
    Polianka.Persist.get(:root_state, Path.join(dir, "root.json"))
  end

  test "R22: overriding an assumption tells the session that made it", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))

    a = %{
      "id" => "L1",
      "type" => "assumption",
      "text" => "Assumed Postgres — which db",
      "by" => %{"node" => "kid1"},
      "fields" => %{"meanwhile" => "wiring the schema"}
    }

    ap = fn e ->
      send(s, {:appended, "t", [%{"type" => "ledger.appended", "payload" => %{"kind" => "entry", "entry" => e}}]})
    end

    ap.(a)
    ap.(%{"id" => "L2", "type" => "agreement", "text" => "use sqlite", "supersedes" => "L1"})
    assert_receive {:delivered, "kid1", text, "steer"}, 2_000
    assert text =~ "[polianka override] Lili overrode your assumption L1"
    assert text =~ "Decision now (L2): use sqlite."
    assert text =~ ~s(You noted meanwhile: "wiring the schema")
    ap.(%{"id" => "L3", "type" => "agreement", "text" => "x", "supersedes" => "L2"})
    refute_receive {:delivered, _, _, _}, 200
    GenServer.stop(s)
  end

  test "J63: a notice is a passive manager line: no wake, rides the next digest", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    :ok = Server.notice(s, "deploy check failed")
    refute_receive {:delivered, _, _, _}, 300
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", text, "follow_up"}, 2_000
    assert text =~ "[polianka] deploy check failed"
    GenServer.stop(s)
  end

  test "J55: startup phase timings are recorded once", %{dir: dir} do
    s = start(dir, [])
    :ok = Server.turn_started(s, "mgr")
    :ok = Server.turn_started(s, "mgr")
    tm = Server.state(s).timings
    assert Enum.sort(Map.keys(tm)) == ~w(manager_ready root_started state_loaded)
    assert tm["root_started"] <= tm["state_loaded"] and tm["state_loaded"] <= tm["manager_ready"]
    GenServer.stop(s)
  end

  test "an item is delivered to the manager as one digest, and its batch ends with the command", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", text, "follow_up"}, 2_000
    assert text =~ "[polianka] a needs the manager"
    assert text =~ ~r/\[mq_batch mq_[0-9a-f]+\]$/
    eventually(fn -> saved(dir)["inflight"] == [] and saved(dir)["pending"] == [] end)
    GenServer.stop(s)
  end

  test "a settled manager turn exports nothing to pi (jcode → pi was removed); a stray export timer is harmless", %{
    dir: dir
  } do
    me = self()
    s = start(dir, deliver: deliver_to(me), pi_export: fn -> send(me, :exported) end, export_ms: 50)
    send(s, {:session_event, "mgr", %{"ev" => "turn_done"}})
    send(s, :pi_export)
    refute_receive :exported, 300
    assert Process.alive?(s)
    GenServer.stop(s)
  end

  defmodule Sess do
    @moduledoc false
    # stand-in manager session process: forwards nothing, just lives until killed
    def start, do: spawn(fn -> Process.sleep(:infinity) end)
  end

  test "session crash after the send: the batch is not sent again, the command ended it", %{dir: dir} do
    me = self()

    sub = fn "mgr" ->
      p = Sess.start()
      send(me, {:subscribed, p})
      {:ok, p}
    end

    s = start(dir, deliver: deliver_to(me), subscribe: sub, retry_ms: 50)
    assert_receive {:subscribed, p1}, 2_000
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", t1, _}, 2_000
    assert t1 =~ "a blocked"
    eventually(fn -> saved(dir)["inflight"] == [] and saved(dir)["pending"] == [] end)
    send(s, :sweep)
    refute_receive {:delivered, _, _, _}, 200
    Process.exit(p1, :kill)
    refute_receive {:delivered, _, _, _}, 400
    assert_receive {:subscribed, _p2}, 2_000
    send(s, :sweep)
    refute_receive {:delivered, _, _, _}, 300
    GenServer.stop(s)
  end

  test "a failed manager turn does not send a delivered batch again", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()), retry_ms: 50, hold_ms: 150)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, _, _, _}, 2_000
    eventually(fn -> saved(dir)["inflight"] == [] end)
    send(s, {:session_event, "mgr", %{"ev" => "turn_failed", "reason" => "daemon restarted"}})
    refute_receive {:delivered, _, _, _}, 500
    GenServer.stop(s)
  end

  test "init does no file IO: an unwritable dir crashes after start_link returned", %{dir: dir} do
    File.write!(dir, "not a dir")
    Process.flag(:trap_exit, true)
    assert {:ok, pid} = Server.start_link(topic: "t", root_sid: "mgr", dir: Path.join(dir, "x"))
    assert_receive {:EXIT, ^pid, _}, 2_000
  end

  test "killed mid-queue: the batch the command queue had not finished is re-sent exactly once after restart", %{
    dir: dir
  } do
    me = self()
    # first incarnation: the delivery hangs (pi never consumed it), then the server is killed
    hang = fn sid, text, _ ->
      send(me, {:hung, sid, text})
      Process.sleep(:infinity)
    end

    s1 = start(dir, deliver: hang, deliver_ms: 60_000, group_wait_ms: 100)
    :ok = Server.enqueue(s1, item("a"))
    :ok = Server.enqueue(s1, item("b", false))
    assert_receive {:hung, "mgr", _}, 2_000
    assert [%{"items" => items}] = saved(dir)["inflight"]
    assert Enum.map(items, & &1["key"]) |> Enum.sort() == ["a", "b"]
    Process.exit(s1, :kill)
    # the node restarted: the in-memory command queue went with it
    stop_queue()

    s2 = start(dir, deliver: deliver_to(me))
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "a blocked" and text =~ "b blocked"
    # the restart briefing is its own line: the batch itself is not sent a second time
    receive do
      {:delivered, _, note, _} -> refute note =~ "a blocked"
    after
      300 -> :ok
    end

    refute_receive {:delivered, _, _, _}, 300
    eventually(fn -> saved(dir)["inflight"] == [] and saved(dir)["pending"] == [] end)
    GenServer.stop(s2)

    # a third start has nothing left to send
    s3 = start(dir, deliver: deliver_to(me))
    refute_receive {:delivered, _, _, _}, 300
    GenServer.stop(s3)
  end

  test "a failed or timed-out delivery keeps the batch and retries", %{dir: dir} do
    me = self()
    n = :counters.new(1, [])

    flaky = fn sid, text, how ->
      :counters.add(n, 1, 1)

      case :counters.get(n, 1) do
        1 ->
          throw(:boom)

        2 ->
          Process.sleep(:infinity)

        _ ->
          send(me, {:delivered, sid, text, how})
          :ok
      end
    end

    s = start(dir, deliver: flaky, deliver_ms: 100, retry_ms: 50)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", _, _}, 3_000
    assert :counters.get(n, 1) == 3
    eventually(fn -> saved(dir)["inflight"] == [] end)
    GenServer.stop(s)
  end

  test "a batch the command log gives up on is pending once more, then dropped, not retried forever", %{dir: dir} do
    me = self()

    refuse = fn sid, text, how ->
      send(me, {:delivered, sid, text, how})
      {:error, "no such session"}
    end

    s = start(dir, deliver: refuse, retry_ms: 50)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", _, _}, 3_000
    assert_receive {:delivered, "mgr", text, _}, 3_000
    assert text =~ "manager message not delivered"
    refute_receive {:delivered, _, _, _}, 400
    eventually(fn -> saved(dir)["inflight"] == [] and saved(dir)["pending"] == [] end)
    GenServer.stop(s)
  end

  test "not ready: nothing goes out until ready, then one batch", %{dir: dir} do
    ready = :atomics.new(1, [])
    s = start(dir, deliver: deliver_to(self()), ready: fn -> :atomics.get(ready, 1) == 1 end, retry_ms: 50)
    :ok = Server.enqueue(s, item("a"))
    :ok = Server.enqueue(s, item("b"))
    refute_receive {:delivered, _, _, _}, 200
    :atomics.put(ready, 1, 1)
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "2 things need the manager"
    refute_receive {:delivered, _, _, _}, 200
    GenServer.stop(s)
  end

  test "group window: items wait for the window, then leave together", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()), group_wait_ms: 200)
    :ok = Server.enqueue(s, item("a"))
    :ok = Server.enqueue(s, item("b"))
    refute_receive {:delivered, _, _, _}, 100
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "2 things"
    GenServer.stop(s)
  end

  test "wakes, ledger, obligations and view survive a restart", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    assert Server.record_wake(s, "report", "x") == 1
    :ok = Server.append_ledger(s, [%{"id" => "T1"}])

    :ok =
      Server.update_obligations(
        s,
        &put_in(&1, ["msgs"], [%{"from" => "c1", "at" => "2026-01-01T00:00:00Z", "text" => "hi"}])
      )

    :ok = Server.put_view(s, %{"presence" => %{"present" => true}})
    Process.exit(s, :kill)

    s = start(dir, deliver: deliver_to(self()))
    st = Server.state(s)
    assert length(st.wakes) == 1 and st.ledger == [%{"id" => "T1"}] and length(st.obl["msgs"]) == 1
    v = Server.root_view(s, [%{"id" => "c1"}])
    assert v["presence"] == %{"present" => true} and v["root_sid"] == "mgr" and v["children"] == [%{"id" => "c1"}]
    assert Server.record_wake(s, "report", "y") == 2
    GenServer.stop(s)
  end

  test "C30: an unsandboxed turn is audited despite the throttle; a sandboxed one is deferred", %{dir: dir} do
    me = self()

    sess = fn ->
      send(me, :audit_scan)
      []
    end

    s = start(dir, deliver: deliver_to(me), audit: %{repo: Path.join(dir, "norepo"), sessions: sess})
    Server.turn_ended(s, "c1", %{"outcome" => "done"})
    assert_receive :audit_scan, 2_000
    Server.turn_ended(s, "c1", %{"outcome" => "done"})
    refute_receive :audit_scan, 200
    assert is_reference(:sys.get_state(s).audit_t)
    Server.turn_ended(s, "c2", %{"outcome" => "done", "unsandboxed" => true})
    assert_receive :audit_scan, 2_000
    GenServer.stop(s)
  end

  test "C32: a done turn that began a job with no watch is nudged once per run", %{dir: dir} do
    me = self()

    ints = fn _sid ->
      [
        %{
          "id" => "i9",
          "node" => "c1",
          "action" => "compute_submit",
          "began_at" => DateTime.utc_now() |> DateTime.to_iso8601()
        }
      ]
    end

    nudge = %{intents: ints, watches: fn _ -> [] end, send: fn sid, text -> send(me, {:nudge, sid, text}) end}
    s = start(dir, deliver: deliver_to(me), nudge: nudge)
    :ok = Server.turn_started(s, "c1")
    Server.turn_ended(s, "c1", %{"outcome" => "errored", "error" => "x"})
    refute_receive {:nudge, _, _}, 200
    Server.turn_ended(s, "c1", %{"outcome" => "done"})
    assert_receive {:nudge, "c1", text}, 2_000
    assert text =~ "intent i9"
    Server.turn_ended(s, "c1", %{"outcome" => "done"})
    refute_receive {:nudge, _, _}, 200
    GenServer.stop(s)
  end

  test "a done turn ending on a question for Lili in prose with no card open is nudged once per 30 min", %{dir: dir} do
    me = self()
    asks = fn _sid -> [%{"session" => "c2", "status" => "open"}] end

    nudge = %{
      intents: fn _ -> [] end,
      watches: fn _ -> [] end,
      asks: asks,
      send: fn sid, text -> send(me, {:nudge, sid, text}) end
    }

    s = start(dir, deliver: deliver_to(me), nudge: nudge)
    held = "The figure stays held until Lili answers the inclusion question."
    Server.turn_ended(s, "c1", %{"outcome" => "errored", "error" => "x", "last_text" => held})
    refute_receive {:nudge, _, _}, 200
    Server.turn_ended(s, "c1", %{"outcome" => "done", "last_text" => "Landed it."})
    refute_receive {:nudge, _, _}, 200
    Server.turn_ended(s, "c1", %{"outcome" => "done", "last_text" => held})
    assert_receive {:nudge, "c1", text}, 2_000
    assert text =~ "hub_ask"
    Server.turn_ended(s, "c1", %{"outcome" => "done", "last_text" => held})
    refute_receive {:nudge, _, _}, 200
    # c2 already has an open card: nothing to file
    Server.turn_ended(s, "c2", %{"outcome" => "done", "last_text" => held})
    refute_receive {:nudge, _, _}, 200
    GenServer.stop(s)
  end

  test "G45: turn_ended runs the host's after_turn hook", %{dir: dir} do
    me = self()
    s = start(dir, deliver: deliver_to(me), after_turn: fn sid, t -> send(me, {:after, sid, t["outcome"]}) end)
    Server.turn_ended(s, "rv1", %{"outcome" => "done"})
    assert_receive {:after, "rv1", "done"}, 2_000
    GenServer.stop(s)
  end

  test "G40: recovery triages in-doubt intents: harmless closed, live owner woken, manager's handed over", %{dir: dir} do
    me = self()
    s = start(dir, deliver: deliver_to(me))
    began = DateTime.utc_now() |> DateTime.to_iso8601()

    :ok =
      Server.put_view(s, %{
        "obligation_children" => [%{"s" => %{"id" => "c1", "name" => "alpha", "status" => "idle"}, "run" => %{}}],
        "intents" => [
          %{"id" => "i1", "node" => "c1", "action" => "custom", "cmd" => "ls data", "began_at" => began},
          %{"id" => "i2", "node" => "c1", "action" => "submit", "cmd" => "sbatch train.sh", "began_at" => began},
          %{"id" => "i3", "node" => "mgr", "action" => "publish", "cmd" => "git push", "began_at" => began}
        ]
      })

    Process.exit(s, :kill)
    emit = fn type, node, p -> send(me, {:emit, type, node, p}) end
    s = start(dir, deliver: deliver_to(me), emit: emit)

    for id <- ~w(i1 i2 i3),
        do:
          assert_receive(
            {:emit, "intent.completed", _, %{"intent" => ^id, "outcome" => "unknown", "by" => "recovery"}},
            2_000
          )

    assert_receive {:delivered, "c1", wake, _}, 2_000
    assert wake =~ "intent i2"
    assert_receive {:emit, "recovery.briefing", "mgr", %{"briefing_md" => md, "in_doubt" => 3}}, 2_000
    assert md =~ "intent i3" and md =~ "Closed as unknown" and md =~ "Owners asked to settle"
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "[polianka.recovery]"
    GenServer.stop(s)
  end

  test "a restart emits recovery.briefing and tells the manager who waits on whom (R13)", %{dir: dir} do
    me = self()
    s = start(dir, deliver: deliver_to(me))

    :ok =
      Server.update_obligations(
        s,
        &put_in(&1, ["msgs"], [%{"from" => "c1", "at" => "2026-01-01T00:00:00Z", "text" => "need review"}])
      )

    :ok =
      Server.put_view(s, %{
        "obligation_children" => [%{"s" => %{"id" => "c1", "name" => "alpha", "status" => "idle"}, "run" => %{}}],
        "asks" => [%{"id" => "a1"}]
      })

    Process.exit(s, :kill)
    emit = fn type, node, p -> send(me, {:emit, type, node, p}) end
    s = start(dir, deliver: deliver_to(me), emit: emit)
    assert_receive {:emit, "recovery.briefing", "mgr", p}, 2_000
    assert p["clean_shutdown"] == false and p["briefing_md"] =~ "after an unclean exit"
    assert p["briefing_md"] =~ "alpha waits on" and p["open_asks"] == 1
    assert [%{"owner" => "c1"} | _] = p["waits"]
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "[polianka.recovery]" and text =~ "Who waits on whom:" and text =~ "1 open ask"
    GenServer.stop(s)
    # a clean stop says so; a fresh root (no saved state) reports nothing
    s = start(dir, deliver: deliver_to(me), emit: emit)
    assert_receive {:emit, "recovery.briefing", "mgr", %{"clean_shutdown" => true}}, 2_000
    GenServer.stop(s)
    s = start(Path.join(dir, "fresh"), deliver: deliver_to(me), emit: emit)
    refute_receive {:emit, "recovery.briefing", _, _}, 200
    GenServer.stop(s)
  end

  test "answers are routed: manager steer/follow-up, child, held, handler", %{dir: dir} do
    me = self()
    s = start(dir, deliver: deliver_to(me), handler: fn h -> send(me, {:handled, elem(h, 1)}) end)

    assert {:manager, "ok", "steer"} = Server.deliver_answer(s, %{"id" => "a1"}, "ok", %{}, %{manager_idle: false})
    assert_receive {:delivered, "mgr", "ok", "steer"}, 1_000

    assert {:child, "c1", _} =
             Server.deliver_answer(s, %{"id" => "a2", "session" => "c1"}, "yes", %{}, %{children: %{"c1" => %{}}})

    assert_receive {:delivered, "c1", "yes", "follow_up"}, 1_000

    assert {:hold, "c2", "t\nX"} =
             Server.deliver_answer(s, %{"id" => "a3", "session" => "c2", "gate" => %{"module" => "m"}}, "t", %{}, %{
               children: %{"c2" => %{"restart_pending" => true}},
               extra: fn :module_gate, _, _ -> "X" end
             })

    # C31: with a handler, the held answer goes to the edge (the session's after-restart inputs)
    assert_receive {:handled, :hold}, 1_000
    assert Server.state(s).held == []

    assert {:handler, :actions, _, _} =
             Server.deliver_answer(s, %{"id" => "a4", "irreversible_class" => "action"}, "t", %{})

    assert_receive {:handled, :actions}, 1_000
    assert {:unknown, "zz"} = Server.deliver_answer(s, %{"id" => "a5", "session" => "zz"}, "t", %{})
    GenServer.stop(s)
  end

  test "a handler answer with no handler wired is refused with an error, not dropped", %{dir: dir} do
    import ExUnit.CaptureLog
    me = self()
    s = start(dir, deliver: deliver_to(me))

    log =
      capture_log(fn ->
        assert {:error, :no_handler} =
                 Server.deliver_answer(s, %{"id" => "a6", "irreversible_class" => "action"}, "yes", %{})
      end)

    assert log =~ "a6"
    refute_receive {:delivered, _, _, _}, 200
    GenServer.stop(s)
  end

  test "the host's :extra MFA feeds the guard hooks (G32)", %{dir: dir} do
    me = self()
    s = start(dir, deliver: deliver_to(me), extra: {__MODULE__, :extra_hook, [me]})
    ask = %{"id" => "p1", "session" => "c1", "irreversible_class" => "publish", "action" => %{"tool" => "bash"}}

    assert {:child, "c1", "ok\nPRE"} =
             Server.deliver_answer(s, ask, "ok", %{"option" => "approve"}, %{children: %{"c1" => %{}}})

    assert_receive {:hook, :pre_approval, "p1"}
    GenServer.stop(s)
  end

  def extra_hook(me, kind, ask, _ans),
    do:
      (
        send(me, {:hook, kind, ask["id"]})
        "PRE"
      )

  test "overdue obligations owed by the manager wake it once", %{dir: dir} do
    now = 1_795_176_000_000
    s = start(dir, deliver: deliver_to(self()), now: fn -> now end, sweep_ms: 50)

    :ok =
      Server.update_obligations(
        s,
        &put_in(&1, ["msgs"], [%{"from" => "c1", "at" => "2026-11-20T11:00:00.000Z", "text" => "hello"}])
      )

    :ok =
      Server.put_view(s, %{
        "obligation_children" => [%{"s" => %{"id" => "c1", "name" => "alpha", "status" => "idle"}, "run" => %{}}]
      })

    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "alpha waits on you · 1h"
    refute_receive {:delivered, _, _, _}, 300
    GenServer.stop(s)
  end

  test "W7: ask timers stand still while the topic is frozen and run again after", %{dir: dir} do
    Owner.mark("w7", :frozen)
    on_exit(fn -> Owner.unmark("w7") end)
    now = 1_795_176_000_000
    s = start(dir, topic: "w7", deliver: deliver_to(self()), now: fn -> now end, sweep_ms: 50)

    :ok =
      Server.update_obligations(
        s,
        &put_in(&1, ["msgs"], [%{"from" => "c1", "at" => "2026-11-20T11:00:00.000Z", "text" => "hello"}])
      )

    :ok =
      Server.put_view(s, %{
        "obligation_children" => [%{"s" => %{"id" => "c1", "name" => "alpha", "status" => "idle"}, "run" => %{}}]
      })

    refute_receive {:delivered, "mgr", _, _}, 400
    Owner.unmark("w7")
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "alpha waits on you"
    GenServer.stop(s)
  end

  test "stale release watch relaunches when idle", %{dir: dir} do
    me = self()
    rel = %{mine: "A", live: fn -> "B" end, relaunch: fn sha -> send(me, {:relaunch, sha}) end}
    t = :atomics.new(1, [])
    s = start(dir, release: rel, sweep_ms: 30, now: fn -> :atomics.add_get(t, 1, 60_000) end)
    assert_receive {:relaunch, "B"}, 2_000
    assert %{"B" => %{"n" => 1}} = Server.state(s).watch.attempts
    GenServer.stop(s)
  end

  test "a slow release `live` callback does not block the server: the sweep leaves it to a task", %{dir: dir} do
    rel = %{mine: "A", live: fn -> Process.sleep(1_500) && "B" end, relaunch: fn _ -> :ok end}
    s = start(dir, release: rel, sweep_ms: 30)
    Process.sleep(100)
    {us, _} = :timer.tc(fn -> Server.state(s) end)
    assert us < 300_000
    GenServer.stop(s)
  end

  test "code_change upgrades a v1 plain-map state (and v0 without held) to the v3 struct", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    _ = Server.state(s)
    :sys.suspend(s)
    :sys.replace_state(s, &(&1 |> Map.from_struct() |> Map.drop([:vsn, :held, :sub, :sub_ref, :seq])))
    :ok = :sys.change_code(s, Server, 1, [])
    :sys.resume(s)
    st = :sys.get_state(s)
    assert %Server.State{vsn: 3, held: [], seq: 0, stale_probe: nil, stale_at: 0} = st
    assert Server.state(s).held == []
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, _, _, _}, 2_000
    # already current: unchanged
    assert {:ok, ^st} = Server.code_change(3, st, [])
    assert Server.__info__(:attributes)[:vsn] == [3]
    GenServer.stop(s)
  end

  test "H13: a needs item is due after at most 10 s even with a 60 s group window; fyi waits the whole window" do
    at = "2026-01-01T00:00:00Z"
    base = Polianka.Root.Text.parse_iso_ms(at)

    needs =
      MgrQueue.new(group_wait_ms: 60_000) |> MgrQueue.add(%{"key" => "a", "at" => at, "needs" => true, "line" => "l"})

    fyi =
      MgrQueue.new(group_wait_ms: 60_000) |> MgrQueue.add(%{"key" => "b", "at" => at, "needs" => false, "line" => "l"})

    assert MgrQueue.next_due(needs, base) == base + 10_000
    assert MgrQueue.next_due(fyi, base) == base + 60_000
    assert {false, _} = MgrQueue.flush(needs, now: base + 5_000, send: fn _ -> :ok end)
    assert {true, _} = MgrQueue.flush(needs, now: base + 10_000, send: fn _ -> :ok end)
    assert {false, _} = MgrQueue.flush(fyi, now: base + 30_000, send: fn _ -> :ok end)
  end

  test "MgrQueue.flush keeps the batch when send throws or exits" do
    for bad <- [fn _ -> throw(:x) end, fn _ -> exit(:y) end, fn _ -> raise "z" end] do
      q =
        MgrQueue.new() |> MgrQueue.add(%{"key" => "a", "at" => "2026-01-01T00:00:00Z", "needs" => true, "line" => "l"})

      assert {false, q} = MgrQueue.flush(q, now: 0, send: bad)
      assert Enum.map(q.pending, & &1["key"]) == ["a"] and q.inflight == []
    end
  end

  defp eventually(f, n \\ 50) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(40)
        eventually(f, n - 1)
    end
  end

  test "a shutdown through the runtime link saves a clean marker; a crash does not", %{dir: dir} do
    parent =
      spawn(fn ->
        receive do
          :never -> :ok
        end
      end)

    s = start(dir, [])
    _ = Server.state(s)
    ref = Process.monitor(s)
    send(s, {:EXIT, parent, :shutdown})
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}, 2_000
    assert saved(dir)["clean"] == true
    s2 = start(dir, [])
    _ = Server.state(s2)
    ref2 = Process.monitor(s2)
    send(s2, {:EXIT, parent, :boom})
    assert_receive {:DOWN, ^ref2, :process, _, :boom}, 2_000
    assert saved(dir)["clean"] == false
    assert Server.clean_reason?({:shutdown, :x})
  end

  test "a session's turn start does not wait for a busy root", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    :sys.suspend(s)
    t0 = System.monotonic_time(:millisecond)

    r =
      try do
        Server.turn_started(s, "kid1")
      catch
        :exit, why -> {:exit, why}
      end

    dt = System.monotonic_time(:millisecond) - t0
    :sys.resume(s)
    IO.puts("latency root turn_started with a busy root: #{dt} ms")

    assert r == :ok
    assert dt < 500
    # the turn start is still recorded once the root catches up
    assert Map.has_key?(Map.get(:sys.get_state(s), :runs) || %{}, "kid1")
    GenServer.stop(s)
  end
end
