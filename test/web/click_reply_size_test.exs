defmodule PoliankaWeb.ClickReplySizeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PoliankaWeb.SessionLive.Components

  defp tres(assigns), do: render_component(&Components.tres/1, assigns)

  test "a long tool output with a source holds only its first part in the page, and Show all knows where to fetch" do
    out = Enum.map_join(1..4_000, "\n", &"line #{&1} of a long tool output")
    html = tres(out: out, src: "/frag/toolcall/n1/e1")
    assert byte_size(html) < 9_500
    assert html =~ ~s(data-src="/frag/toolcall/n1/e1") and html =~ "Show all (4000 lines)"
    assert html =~ "line 1 of" and not (html =~ "line 4000 of")
  end

  test "an output without a source, or a short one, is rendered whole as before" do
    out = Enum.map_join(1..4_000, "\n", &"line #{&1} of a long tool output")
    assert tres(out: out, src: nil) =~ "line 4000 of"
    short = tres(out: "one\ntwo", src: "/frag/toolcall/n1/e1")
    assert short =~ "one" and short =~ "two"
    refute short =~ "data-tres-all"
  end

  test "the full tool call URL needs a node and an entry id" do
    assert Components.tool_full("n1", %{"entry_id" => "e1"}) == "/frag/toolcall/n1/e1"
    assert Components.tool_full(nil, %{"entry_id" => "e1"}) == nil
    assert Components.tool_full("n1", %{}) == nil
  end
end
