defmodule PoliankaWeb.ToolArgsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.SessionLive.Components

  defp row(name, args),
    do:
      render_component(&Components.entry/1,
        e: %{kind: "tool_call", body: %{tool: %{name: name, args: args}}},
        id: "t-1"
      )

  test "compress shows its full summary as markdown plus start/end chips" do
    long = String.duplicate("word ", 500) <> "THE-END"
    h = row("compress", %{"start" => "m1", "end" => "m9", "intent" => "fold", "summary" => long})
    assert h =~ "tkv" and h =~ "m1" and h =~ "m9"
    assert h =~ "tsum" and h =~ "THE-END"
  end

  test "other tools show every arg as readable JSON, not cut" do
    h =
      row("hub_post", %{
        "takeaway" => "t",
        "tables" => [%{"rows" => [[1, 2]]}],
        "text" => "line1\nline2" <> String.duplicate("x", 3000) <> "TAIL"
      })

    assert h =~ "tjson" and h =~ "TAIL" and h =~ "&quot;tables&quot;"
    assert Components.pretty_args(%{"a" => "x\ny"}) == "{\n  \"a\": \"x\ny\"\n}"
  end
end
