defmodule PoliankaWeb.SidebarStartingTest do
  # a session that is starting up counts as working in the sidebar, never idle or blank
  use ExUnit.Case, async: true
  alias PoliankaWeb.Sidebar
  import Phoenix.LiveViewTest, only: [render_component: 2]

  test "the sidebar dot draws a starting session with the working style" do
    html = render_component(&Sidebar.dot/1, st: "starting")
    assert html =~ "dot s-working"
    refute html =~ "s-starting"
  end

  test "a starting session is live and shows as working" do
    s = %{"id" => "s1", "status" => "starting"}
    assert Sidebar.live?(s)
    assert Sidebar.now(s, "starting", 0) == {"working", "live"}
    assert Sidebar.state_word(%{status: "starting", live: true, done: false, unread: nil}) == {"working", "working"}
  end

  test "an errored start is not live and shows as failed" do
    s = %{"id" => "s1", "status" => "errored", "status_detail" => "boom"}
    refute Sidebar.live?(s)
    assert Sidebar.state_word(%{status: "errored", live: false, done: false, unread: nil}) == {"failed", "failed"}
  end

  test "idle and complete sessions are not live" do
    refute Sidebar.live?(%{"id" => "s1", "status" => "idle"})
    refute Sidebar.live?(%{"id" => "s1", "status" => "complete"})
    assert Sidebar.live?(%{"id" => "s1", "status" => "working"})
  end
end
