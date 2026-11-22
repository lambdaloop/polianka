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
    [e | _] = evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "interrupted_by" => "send_now", "retried" => %{"count" => 2}, "quiet" => true}})
    assert %{"interrupted_by" => "send_now", "retried" => %{"count" => 2}, "quiet" => true, "turn_kind" => "housekeeping"} = e["payload"]
    [_, err | _] = evs(%{"ev" => "turn_failed", "turn" => %{"outcome" => "errored", "error" => "overloaded_error", "retried" => %{"count" => 3}}})
    assert %{"type" => "turn.error", "payload" => %{"retried" => 3}} = err
  end

  test "C33: a settled turn reports done, waiting or errored unless it contacted its parent" do
    [r] = of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "last_text" => "all done", "name" => "w"}}), "session.reported")
    assert %{"reason" => "done", "takeaway" => "all done", "name" => "w", "session" => "s_1"} = r["payload"]
    [r] = of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "quiet" => true}}), "session.reported")
    assert %{"reason" => "waiting", "waiting_for" => "nothing (housekeeping)"} = r["payload"]
    [r] = of(evs(%{"ev" => "turn_failed", "turn" => %{"outcome" => "errored", "error" => "boom"}}), "session.reported")
    assert %{"reason" => "errored", "takeaway" => "boom"} = r["payload"]
    assert of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "tools_used" => ["contact_parent"]}}), "session.reported") == []
    assert of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "interrupted_by" => "send_now"}}), "session.reported") == []
    assert of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "role" => "root"}}), "session.reported") == []
  end

  test "C40: a final launch failure emits turn.error and an errored report" do
    es = evs(%{"ev" => "launch_failed", "reason" => "enoent", "name" => "w"})
    assert [%{"type" => "turn.error"}, %{"type" => "session.reported", "payload" => %{"reason" => "errored", "name" => "w"}}] = es
    assert [%{"type" => "turn.error"}] = evs(%{"ev" => "launch_failed", "reason" => "enoent", "role" => "root"})
  end

  test "J9/J13/J22: queue, model switches and context update session.status" do
    assert [%{"payload" => %{"pending_inputs_count" => 3}}] = evs(%{"ev" => "queue_update", "steering" => ["a"], "follow_up" => ["b", "c"]})
    assert [%{"payload" => %{"model" => "claude/x", "thinking" => "high"}}] = evs(%{"ev" => "model_change", "model" => "claude/x", "level" => "high"})
    [st] = of(evs(%{"ev" => "turn_done", "turn" => %{"outcome" => "done", "context" => %{"tokens" => 5, "context_window" => 100}}}), "session.status")
    assert st["payload"] == %{"context_tokens" => 5, "context_window" => 100}
  end

  test "J16/J13: thinking and model_change transcript entries" do
    assert [%{"kind" => "thinking"}] = Native.entries(Server.link_event(%{"ev" => "thinking", "id" => "t1", "sid" => "s_1", "text" => "hm"}))
    assert [%{"kind" => "model_change"}] = Native.entries(Server.link_event(%{"ev" => "model_change", "id" => "m1", "sid" => "s_1", "text" => "a/b"}))
  end
end
