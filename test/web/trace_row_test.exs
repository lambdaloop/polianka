defmodule PoliankaWeb.TraceRowTest do
  use ExUnit.Case, async: false
  require Phoenix.LiveViewTest

  # a root-injected polianka.trace custom entry, as the topic manager's transcript receives it
  defp trace_entry(text, ref) do
    body = %{"text" => text, "custom_type" => "polianka.trace"}
    body = if ref, do: Map.put(body, "ref", ref), else: body
    %{"kind" => "custom", "id" => "c_tr1", "body" => body, "ts" => "2026-11-25T02:00:00Z"}
  end

  defp render_row(e) do
    Phoenix.LiveViewTest.render_component(&PoliankaWeb.SessionLive.Components.entry/1, e: e, id: "e1", nid: "root")
  end

  test "trace row links the named child session and shows the quoted text without quotes" do
    html = render_row(trace_entry(~s(trace: Lili → fix-login "use the staging db" [cid_9]), "s1"))

    assert html =~ ~s(class="entry trace xrow")
    assert html =~ ~s(href="/n/s1")
    assert html =~ ~s(class="tr-who")
    assert html =~ ">fix-login</a>"
    assert html =~ ~s(<span class="tr-t">use the staging db</span>)
    refute html =~ ~s(<span class="tr-t">"use)
  end

  test "trace row without a ref renders the name as plain text, no link" do
    html = render_row(trace_entry(~s(trace: Lili → fix-login "hi" [cid_9]), nil))

    assert html =~ ~s(class="entry trace xrow")
    refute html =~ ~s(href="/n/)
    assert html =~ ~s(<span class="tr-who">fix-login</span>)
  end

  test "a trace row for a line that is not said (task-card edit style) keeps its text unquoted" do
    html = render_row(trace_entry("trace: Lili → fix-login edited its task card [cid_10]", "s1"))

    assert html =~ ~s(class="entry trace xrow")
    assert html =~ "edited its task card"
  end
end
