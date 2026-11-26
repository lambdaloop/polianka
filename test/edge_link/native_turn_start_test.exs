defmodule Polianka.EdgeLink.NativeTurnStartTest do
  # the session's turn-start status reaches the projection as session.status with turn_start, which clears declared-done
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native
  alias Polianka.Session.Server

  defp evs(ev), do: Native.protocol_events(Server.link_event(Map.merge(%{"id" => "j:status:1:1", "sid" => "s_1"}, ev)))

  test "a status with turn_start keeps the flag in the payload" do
    assert [%{"type" => "session.status", "payload" => %{"status" => "working", "turn_start" => true}}] =
             evs(%{"ev" => "status", "status" => "working", "status_detail" => "thinking", "turn_start" => true})
  end

  test "an ordinary status has no turn_start key" do
    assert [%{"type" => "session.status", "payload" => p}] =
             evs(%{"ev" => "status", "status" => "idle", "status_detail" => "finished"})

    refute Map.has_key?(p, "turn_start")
  end
end
