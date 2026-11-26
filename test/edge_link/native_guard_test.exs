defmodule Polianka.EdgeLink.NativeGuardTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native
  alias Polianka.Session.Server

  # X7: a blocked gate call reaches the hub as guard.decision
  test "a blocked gate call -> guard.decision blocked with tool, check and excerpt" do
    gi = %{"tool" => "bash", "tool_call_id" => "tc1", "cmd" => "git push origin master"}
    ev = Server.guard_decision_event("s_1", gi, "git push needs Lili")
    assert [e] = Native.protocol_events(Server.link_event(ev))

    assert %{
             "type" => "guard.decision",
             "node" => "s_1",
             "takeaway" => "blocked bash: git push needs Lili",
             "payload" => %{
               "tool" => "bash",
               "tool_call_id" => "tc1",
               "check" => "policy",
               "decision" => "blocked",
               "cmd_excerpt" => "git push origin master",
               "why" => %{"by" => "rule"}
             }
           } = e

    assert "guard.decision:s_1:guard:" <> _ = e["id"]
  end

  test "hold check is kept; a missing tool becomes an empty string" do
    ev = Server.guard_decision_event("s_2", %{"check" => "hold"}, "On hold")
    assert [%{"payload" => %{"check" => "hold", "tool" => ""}}] = Native.protocol_events(Server.link_event(ev))
  end
end
