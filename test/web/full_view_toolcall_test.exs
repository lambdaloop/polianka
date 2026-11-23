defmodule PoliankaWeb.FullViewToolcallTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.{FullViewController, SessionLive.Components}
  import Phoenix.LiveViewTest, only: [render_component: 2]

  test "29: a cut card offers the ?full=1 re-pull and a failed pull says why" do
    e = %{"body" => %{"tool" => %{"name" => "write", "args" => "abc", "args_cut" => true, "call_id" => "c1"}}}
    html = FullViewController.tool_html(e, nil)
    assert html =~ ~s(href="?full=1")
    assert html =~ "the workstation cut long args"
    assert FullViewController.tool_html(e, nil, "the workstation didn't answer") =~ "the workstation didn&#39;t answer"
    refute FullViewController.tool_html(put_in(e, ["body", "tool", "args_cut"], false), nil) =~ "full=1"
  end

  test "H27: a long tool output gets Show all (N lines), a short one does not" do
    long = Enum.map_join(1..30, "\n", &"line #{&1}")
    html = render_component(&Components.tres/1, out: long)
    assert html =~ "data-tres-all"
    assert html =~ "Show all (30 lines)"
    refute render_component(&Components.tres/1, out: "ok") =~ "data-tres-all"
  end

  test "H27: modal.js keeps Show all / Raw per card across re-renders" do
    js = File.read!(Path.join(:code.priv_dir(:polianka), "static/modal.js"))
    assert js =~ "updated: function () { tcApply(this.el); }"
    assert js =~ "[data-tres-all],[data-tc-raw]"
  end
end
