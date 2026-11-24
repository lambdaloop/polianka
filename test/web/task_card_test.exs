defmodule PoliankaWeb.TaskCardTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.SessionLive.Components

  test "a session started from a revised proposal shows the revision and its task diff" do
    t = %{"task" => "redesign the composer\nkeep it small", "done_when" => [], "revision" => %{"from" => 1, "to" => 2, "prev_task" => "redesign the composer"}}
    html = render_component(&Components.task_card/1, t: t, nid: "s_1")
    assert html =~ "data-tc-rev"
    assert html =~ "Revised v1 → v2"
    assert html =~ ~r/class="dp"><span class="pm"[^>]*>\+<\/span>keep it small/
  end

  test "an unrevised task card has no revision row" do
    html = render_component(&Components.task_card/1, t: %{"task" => "do it", "done_when" => []}, nid: "s_1")
    refute html =~ "data-tc-rev"
  end
end
