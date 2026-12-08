defmodule Polianka.Edge.RuntimeBusyQueuedTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime

  test "a command of any other kind that timed out is queued, not failed, so a retry does not run it twice" do
    reply = Runtime.timed_out(self(), %{"op" => "relaunch", "session" => "s_1", "id" => "c1"})

    assert reply["accepted"] == true
    assert reply["queued"] == true
    assert reply["detail"] =~ "do not repeat"
    refute Map.has_key?(reply, "error")
  end

  test "a model list read that timed out says it did not answer, it is not queued as a success" do
    reply =
      Runtime.timed_out(self(), %{
        "op" => "rpc",
        "session" => "s_1",
        "id" => "c2",
        "rpc" => %{"type" => "get_available_models"}
      })

    assert reply["accepted"] == false
    assert reply["error"] =~ "did not answer the model list in time"
    refute Map.has_key?(reply, "queued")
  end
end
