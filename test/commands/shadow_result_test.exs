defmodule Polianka.Commands.ShadowResultTest do
  use ExUnit.Case, async: true

  alias Polianka.Commands.Shadow

  test "a command.result payload keeps the queue timing its command reported" do
    timing = %{"submitted_ms" => 5, "received_ms" => 6, "launched_ms" => 7, "attempts" => 1}
    result = Shadow.result(%{"status" => "ok", "id" => "c1", "node" => "n1", "timing" => timing})

    assert result["result"]["timing"] == timing
    assert result["state"] == "done"
  end

  test "a command.result payload without timing has no timing key" do
    result = Shadow.result(%{"status" => "ok", "id" => "c2", "node" => "n1"})

    refute Map.has_key?(result["result"], "timing")
  end
end
