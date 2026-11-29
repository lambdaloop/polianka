defmodule Polianka.Edge.RuntimeBusyQueuedTest do
  use ExUnit.Case, async: true

  test "a command of any other kind that timed out is queued, not failed, so a retry does not run it twice" do
    reply = Polianka.Edge.Runtime.timed_out(self(), %{"op" => "relaunch", "session" => "s_1", "id" => "c1"})

    assert reply["accepted"] == true
    assert reply["queued"] == true
    assert reply["detail"] =~ "do not repeat"
    refute Map.has_key?(reply, "error")
  end
end
