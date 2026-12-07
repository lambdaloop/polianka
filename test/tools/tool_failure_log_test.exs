defmodule Polianka.Tools.ToolFailureLogTest do
  # A tool write that fails is answered without retry, so the edge drops the queued call. Its reason
  # must reach the node log: before this, a failed hub_claim left no trace at all.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Polianka.Topic.Tools

  test "a failed tool write is logged with its tool, request id and reason" do
    frame = %{"tool" => "hub_claim", "req_id" => "01M949294HSBD03YC9WSGZXHGR"}

    log = capture_log(fn -> assert :ok = Tools.log_failure(:warning, frame, "event store: :timeout") end)

    assert log =~ "[warning]"
    assert log =~ "hub_claim"
    assert log =~ "01M949294HSBD03YC9WSGZXHGR"
    assert log =~ "was not recorded: event store: :timeout"
  end

  test "an exception in a tool write is logged at error level" do
    frame = %{"tool" => "hub_post", "req_id" => "01M94B1N4CSGAKZWX9CJQY2R26"}

    log = capture_log(fn -> Tools.log_failure(:error, frame, "boom") end)

    assert log =~ "[error]"
    assert log =~ "hub_post (req 01M94B1N4CSGAKZWX9CJQY2R26) was not recorded: boom"
  end
end
