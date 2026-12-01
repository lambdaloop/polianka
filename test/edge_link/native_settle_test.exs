defmodule Polianka.EdgeLink.NativeSettleTest do
  @moduledoc "C24/C26 turn.ended notes, C33 settle reports, C40 launch failure, J9/J13/J22 session.status."
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native
  alias Polianka.Session.Server

  defp evs(ev), do: Native.protocol_events(Server.link_event(Map.merge(%{"id" => "j:x:1", "sid" => "s_1"}, ev)))
  defp of(es, type), do: Enum.filter(es, &(&1["type"] == type))

  test "C24/C26: stopped_by, interrupted_by, retried and quiet reach turn.ended" do
    by = %{"by" => "lili"}
    [e | _] = evs(%{"ev" => "turn_stopped", "turn" => %{"outcome" => "aborted", "stopped_by" => by}})
    assert %{"type" => "turn.ended", "payload" => %{"outcome" => "aborted", "stopped_by" => ^by}} = e

    [e | _] =
      evs(%{
        "ev" => "turn_done",
        "turn" => %{"outcome" => "done", "interrupted_by" => "send_now", "retried" => %{"count" => 2}, "quiet" => true}
      })

    assert %{
             "interrupted_by" => "send_now",
             "retried" => %{"count" => 2},
             "quiet" => true,
             "turn_kind" => "housekeeping"
           } = e["payload"]

    [_, err | _] =
      evs(%{
        "ev" => "turn_failed",
        "turn" => %{"outcome" => "errored", "error" => "overloaded_error", "retried" => %{"count" => 3}}
      })

    assert %{"type" => "turn.error", "payload" => %{"retried" => 3}} = err
  end

  test "C33: a settled turn reports done, waiting or errored unless it contacted its parent" do
    [r] =
      of(
        evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "last_text" => "all done", "name" => "w"}}),
        "session.reported"
      )

    assert %{"reason" => "done", "takeaway" => "all done", "name" => "w", "session" => "s_1"} = r["payload"]
    [r] = of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "quiet" => true}}), "session.reported")
    assert %{"reason" => "waiting", "waiting_for" => "nothing (housekeeping)"} = r["payload"]
    [r] = of(evs(%{"ev" => "turn_failed", "turn" => %{"outcome" => "errored", "error" => "boom"}}), "session.reported")
    assert %{"reason" => "errored", "takeaway" => "boom"} = r["payload"]

    assert of(
             evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "tools_used" => ["contact_parent"]}}),
             "session.reported"
           ) == []

    assert of(
             evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "interrupted_by" => "send_now"}}),
             "session.reported"
           ) == []

    assert of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "role" => "root"}}), "session.reported") == []
  end

  test "D65: settle signals choose the interim or final report card" do
    t =
      &evs(%{
        "ev" => "turn_done",
        "turn" => Map.merge(%{"outcome" => "done", "last_text" => "I'll check back when it finishes"}, &1)
      })

    [r] = of(t.(%{"settle" => %{"final_report" => true, "watches" => 1}}), "session.reported")
    assert %{"reason" => "done"} = r["payload"]

    [r] =
      of(t.(%{"last_text" => "built it", "settle" => %{"final_report" => false, "watches" => 2}}), "session.reported")

    assert %{"reason" => "waiting", "waiting_for" => "2 watches"} = r["payload"]
    [r] = of(t.(%{"settle" => %{"final_report" => false, "watches" => 1}}), "session.reported")
    assert %{"reason" => "waiting", "waiting_for" => "a watch"} = r["payload"]
    [r] = of(t.(%{}), "session.reported")
    assert %{"reason" => "waiting", "waiting_for" => "a run"} = r["payload"]
  end

  test "D65: Session.Server.settle_signals sees a report.json written this run" do
    dir = Path.join(System.tmp_dir!(), "pe-settle-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join([dir, ".pi"]))
    File.write!(Path.join([dir, ".pi", "hub.json"]), "{}")
    on_exit(fn -> File.rm_rf(dir) end)
    d = %{id: "s_9", name: "w9", cwd: dir, topic: "t-none-#{System.unique_integer([:positive])}"}
    now = System.system_time(:millisecond)
    assert %{"final_report" => false, "watches" => 0} = Server.settle_signals(d, now)
    File.mkdir_p!(Path.join([dir, "dev", "sessions", "w9"]))
    File.write!(Path.join([dir, "dev", "sessions", "w9", "report.json"]), "{}")
    assert %{"final_report" => true} = Server.settle_signals(d, now)
    assert %{"final_report" => false} = Server.settle_signals(d, now + 60_000)
  end

  test "C40: a final launch failure emits turn.error and an errored report" do
    es = evs(%{"ev" => "launch_failed", "reason" => "enoent", "name" => "w"})

    assert [
             %{"type" => "turn.error"},
             %{"type" => "session.reported", "payload" => %{"reason" => "errored", "name" => "w"}}
           ] = es

    assert [%{"type" => "turn.error"}] = evs(%{"ev" => "launch_failed", "reason" => "enoent", "role" => "root"})
  end

  test "J9/J13/J22: queue, model switches and context update session.status" do
    assert [%{"payload" => %{"pending_inputs_count" => 3}}] =
             evs(%{"ev" => "queue_update", "steering" => ["a"], "follow_up" => ["b", "c"]})

    # a change jcode made sets the row thinking to the level it runs, and logs it (session.effort, origin jcode)
    assert [
             %{"type" => "session.status", "payload" => %{"model" => "claude/x", "thinking" => "high"}},
             %{"type" => "session.effort", "payload" => %{"effort" => "high", "origin" => "jcode"}}
           ] = evs(%{"ev" => "model_change", "model" => "claude/x", "level" => "high"})

    # the first report of a session (silent) never writes the thinking: a jcode default must not overwrite the choice
    assert [%{"type" => "session.status", "payload" => %{"model" => "claude/x"} = ps}, _] =
             evs(%{"ev" => "model_change", "silent" => true, "model" => "claude/x", "level" => "high"})

    refute Map.has_key?(ps, "thinking")

    assert [
             %{"type" => "session.status", "payload" => %{"model" => "claude/x"} = pl2},
             %{"type" => "session.effort", "payload" => %{"effort" => "xhigh"}}
           ] = evs(%{"ev" => "applied", "model" => "claude/x", "level" => "xhigh"})

    refute Map.has_key?(pl2, "thinking")

    assert [%{"type" => "session.effort", "payload" => %{"effort" => "low", "origin" => "jcode"}}] =
             evs(%{"ev" => "applied", "level" => "low"})

    assert [] = Native.entries(Server.link_event(%{"ev" => "applied", "id" => "a1", "sid" => "s_1", "level" => "low"}))

    [st] =
      of(
        evs(%{
          "ev" => "turn_done",
          "turn" => %{"outcome" => "done", "context" => %{"tokens" => 5, "context_window" => 100}}
        }),
        "session.status"
      )

    assert st["payload"] == %{"context_tokens" => 5, "context_window" => 100}
  end

  test "J16/J13: thinking and model_change transcript entries" do
    assert [%{"kind" => "thinking"}] =
             Native.entries(Server.link_event(%{"ev" => "thinking", "id" => "t1", "sid" => "s_1", "text" => "hm"}))

    assert [%{"kind" => "model_change"}] =
             Native.entries(Server.link_event(%{"ev" => "model_change", "id" => "m1", "sid" => "s_1", "text" => "a/b"}))
  end
end
