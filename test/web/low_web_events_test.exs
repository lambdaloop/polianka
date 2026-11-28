defmodule PoliankaWeb.LowWebEventsTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.{TableController, SessionLive.Commands}

  test "a bad table offset falls back to the first page" do
    assert TableController.offset_param(nil) == 0
    assert TableController.offset_param("40") == 40
    assert TableController.offset_param("-1") == 0
    assert TableController.offset_param("abc") == 0
  end

  test "an unknown topic_op on the session page is an error, not a crash" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, node: %{topic_id: "t_1"}}}
    socket = Commands.event("topic_op", %{"op" => "no_such_op"}, socket)
    assert socket.assigns.send_error =~ "unknown topic operation"
  end

  test "an unreadable health report is a degraded 503 body, not a crash" do
    assert {200, %{"a" => "1"}} = PoliankaWeb.HealthController.body(%{a: "1"})
    assert {503, %{"status" => "degraded"}} = PoliankaWeb.HealthController.body(%URI{})
    assert {503, %{"status" => "degraded"}} = PoliankaWeb.HealthController.body(:oops)
  end
end
