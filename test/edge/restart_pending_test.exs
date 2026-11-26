defmodule Polianka.Edge.RestartPendingTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime
  alias Polianka.Root.AskRouting

  test "a module-gate answer for a session awaiting its access restart is held for the restart (C31)" do
    sessions = %{
      "s_a" => %{"id" => "s_a", "topic" => "t", "access_pending_restart" => true},
      "s_b" => %{"id" => "s_b", "topic" => "t"},
      "s_c" => %{"id" => "s_c", "topic" => "other"}
    }

    kids = Runtime.routing_children(sessions, "t")
    assert kids == %{"s_a" => %{"restart_pending" => true}, "s_b" => %{"restart_pending" => false}}
    ask = %{"id" => "q1", "session" => "s_a", "gate" => %{"module" => "spec"}}
    assert {:hold, "s_a", "ok"} = AskRouting.route(ask, "ok", %{}, %{root_sid: "s_root", children: kids})

    assert {:child, "s_b", "ok"} =
             AskRouting.route(%{ask | "session" => "s_b"}, "ok", %{}, %{root_sid: "s_root", children: kids})
  end
end
