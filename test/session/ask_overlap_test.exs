defmodule Polianka.Session.AskOverlapTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server.Frames

  defp d, do: %{id: "s1", jsid: "j1", daemon_epoch: "e1", conn: self(), ask: "sdk-1"}

  test "B193: a second question while one is open is refused and the first stays open" do
    ev = %{"ev" => "tool_call", "name" => "polianka_ask", "call_id" => "sdk-2", "input" => %{"question" => "again?"}}

    assert {:keep_state, %{ask: "sdk-1"}} = Frames.frame(ev, :waiting_ask, d())

    assert_received {:"$gen_cast", {:send, %{req: "tool_result", call_id: "sdk-2", error: error}}}
    assert error =~ "still open"
  end
end
