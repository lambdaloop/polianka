defmodule Polianka.Tools.DispatchUnknownTopicTest do
  # A tool call with no running topic is answered without retry, so the edge drops the queued call.
  # Its request id and tool must reach the node log: before this, the drop left no trace at all.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Polianka.Tools.Dispatch

  test "a tool call with no running topic is answered as an error and logged" do
    frame = %{
      "t" => "tool_req",
      "req_id" => "01M9TESTUNKNOWNTOPIC0001",
      "tool" => "hub_claim",
      "session_id" => "s_no_such_session_for_dispatch_test"
    }

    log =
      capture_log(fn ->
        send(self(), {:res, Dispatch.handle(frame)})
      end)

    assert_received {:res, res}
    assert res["ok"] == false
    assert res["text"] == "hub_claim: unknown topic"
    refute res["retry"]
    assert log =~ "[warning]"
    assert log =~ "hub_claim"
    assert log =~ "01M9TESTUNKNOWNTOPIC0001"
    assert log =~ "has no running topic, not recorded"
  end
end
