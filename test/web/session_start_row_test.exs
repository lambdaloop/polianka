defmodule PoliankaWeb.SessionStartRowTest do
  # a session that is coming up shows one 'Starting up…' row in its chat; a failed start shows the reason
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.SessionLive.Components

  defp row(s), do: render_component(&Components.start_row/1, s: s, nid: "n1")

  test "a starting session shows the Starting up row with the elapsed hook" do
    html = row(%{"id" => "s1", "status" => "starting", "last_activity_at" => "2026-01-01T00:00:00Z"})
    assert html =~ "Starting up…"
    assert html =~ ~s(id="start-n1")
    assert html =~ ~s(phx-hook="StartElapsed")
    assert html =~ ~s(data-since="2026-01-01T00:00:00Z")
    refute html =~ "start the session"
  end

  test "a failed start turns the row into an error with the reason" do
    html = row(%{"id" => "s1", "status" => "errored", "status_detail" => "connect timeout"})
    assert html =~ "start the session"
    assert html =~ ~s(role="alert")
    assert html =~ "connect timeout"
    refute html =~ "Starting up"
  end

  test "an idle session shows no start row" do
    assert String.trim(row(%{"id" => "s1", "status" => "idle"})) == ""
  end
end
