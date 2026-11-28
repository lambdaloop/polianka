defmodule Polianka.Session.StatusEmitTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server
  alias Polianka.EdgeLink.Native

  defp d, do: %Server.Data{id: "s1", jsid: "j1", link: nil}

  test "C37: turn transitions map to working / waiting_ask / idle with a detail" do
    assert Server.status_for(d(), %{"ev" => "user", "text" => "go"}) == {"working", "thinking"}
    assert Server.status_for(d(), %{"ev" => "tool_start", "name" => "bash", "call_id" => "c"}) == {"working", "bash"}

    assert {"waiting_ask", "waiting for Lili: which one?"} =
             Server.status_for(d(), %{
               "ev" => "tool_call",
               "name" => "polianka_ask",
               "call_id" => "c",
               "input" => %{"question" => "which one?"}
             })

    # a question that is not text does not crash the session
    assert {"waiting_ask", "waiting for Lili: a question"} =
             Server.status_for(d(), %{
               "ev" => "tool_call",
               "name" => "polianka_ask",
               "call_id" => "c",
               "input" => %{"question" => %{"x" => 1}}
             })

    assert Server.status_for(d(), %{"ev" => "turn_done", "turn" => %{"last_text" => "built it\nmore"}}) ==
             {"idle", "done: built it"}

    assert Server.status_for(Map.put(d(), :on_hold, true), %{"ev" => "turn_done", "turn" => %{}}) == {"idle", "on hold"}
    assert Server.status_for(d(), %{"ev" => "text_delta", "text" => "x"}) == nil
  end

  test "C38: a status link event becomes the session row's session.status" do
    ev =
      Server.link_event(%{"ev" => "status", "id" => "j1:status:1:1", "status" => "working", "status_detail" => "bash"})

    ev = put_in(ev, ["payload", "sid"], "s1")

    assert [
             %{
               "type" => "session.status",
               "node" => "s1",
               "payload" => %{"status" => "working", "status_detail" => "bash"}
             }
           ] =
             Native.protocol_events(ev)
  end

  test "C20: a relaunched daemon reconciles the session's bg tasks to none" do
    assert Server.reconcile_event(d(), %{"jsid" => "j0"}, :reattached) == nil
    assert Server.reconcile_event(d(), %{}, :launched) == nil
    ev = Server.reconcile_event(d(), %{"jsid" => "j0"}, :launched)
    le = Server.link_event(ev) |> put_in(["payload", "sid"], "s1")

    assert [
             %{
               "type" => "subagent.reconcile",
               "payload" => %{"node" => "s1", "live" => [], "reason" => "jcode daemon restarted"}
             }
           ] =
             Native.protocol_events(le)
  end
end
