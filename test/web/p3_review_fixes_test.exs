defmodule PoliankaWeb.P3ReviewFixesTest do
  use ExUnit.Case, async: false

  alias PoliankaWeb.{Read, Sidebar, SessionLive}

  test "node page partial text follows the real {:stream, nid, jcode_event} shape" do
    s = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, partial: nil}}
    s = SessionLive.on_stream(s, %{"ev" => "text_delta", "text" => "Hel"})
    s = SessionLive.on_stream(s, %{"ev" => "text_delta", "text" => "lo"})
    assert s.assigns.partial == "Hello"
    s = SessionLive.on_stream(s, %{"ev" => "tool_start"})
    assert s.assigns.partial == "Hello"
    assert SessionLive.on_stream(s, %{"ev" => "turn_done"}).assigns.partial == nil
  end

  test "sidebar coalesces topics_changed into one reload and only continues to views with handle_info" do
    s = %Phoenix.LiveView.Socket{view: PoliankaWeb.HomeLive, assigns: %{__changed__: %{}}}
    assert {:halt, s} = Sidebar.side_refresh({:topics_changed}, s)
    assert s.assigns.side_reload_pending
    assert {:halt, ^s} = Sidebar.side_refresh({:topics_changed}, s)
    assert_receive :side_reload, 1000
    refute_receive :side_reload, 700
    assert {:cont, s2} = Sidebar.side_refresh(:side_reload, s)
    refute s2.assigns.side_reload_pending
    assert is_list(s2.assigns.side)
  end

  test "node -> topic cache lives in ETS" do
    Read.init_cache()
    Read.remember_node("n_cache_test", "t_cache_test")
    assert :ets.lookup(:polianka_web_node_topic, "n_cache_test") == [{"n_cache_test", "t_cache_test"}]
    assert {:ok, "t_cache_test"} = Read.topic_of("n_cache_test")
  end
end
