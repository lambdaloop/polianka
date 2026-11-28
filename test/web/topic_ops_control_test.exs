defmodule PoliankaWeb.TopicOpsControlTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.TopicOps

  defmodule Acts do
    def topic_move_preview("t1", to),
      do: {:ok, %{"plan" => %{"from" => "/a", "to" => to, "blockers" => []}, "hash" => "h1"}}

    def topic_move_preview(_, _), do: {:ok, %{"plan" => %{"blockers" => ["target_exists"]}, "hash" => "h2"}}
    def topic_move("t1", "/b", "h1"), do: {:ok, %{"from" => "/a", "to" => "/b"}}
    def topic_move(_, _, _), do: {:error, :plan_changed}
    def topic_move_undo(_), do: {:error, :nothing_to_undo}
  end

  defp socket(tid, extra \\ []) do
    base = %{__changed__: %{}, tid: tid, actions: Acts, kind: nil, preview: nil, error: nil, note: nil}
    %Phoenix.LiveView.Socket{assigns: Enum.into(extra, base)}
  end

  test "renders the topic tools" do
    html = render_component(TopicOps, id: "tops", tid: "t1", actions: Acts)
    assert html =~ "Merge into another topic" and html =~ "Move topic folder" and html =~ "Undo last rename"
  end

  test "move previews first, confirms only the previewed plan" do
    {:noreply, s} = TopicOps.handle_event("open", %{"kind" => "move"}, socket("t1"))
    assert s.assigns.kind == "move"
    {:noreply, s} = TopicOps.handle_event("preview", %{"arg" => "/b"}, s)
    assert %{plan: %{"to" => "/b"}, hash: "h1"} = s.assigns.preview
    {:noreply, s} = TopicOps.handle_event("confirm", %{}, s)
    assert s.assigns.note == "move done" and s.assigns.preview == nil
  end

  test "blockers render and a stale plan shows its error; undo with nothing shows the error" do
    {:noreply, s} = TopicOps.handle_event("open", %{"kind" => "move"}, socket("t2"))
    {:noreply, s} = TopicOps.handle_event("preview", %{"arg" => "/x"}, s)
    assert s.assigns.preview.plan["blockers"] == ["target_exists"]
    {:noreply, s} = TopicOps.handle_event("confirm", %{}, s)
    assert s.assigns.error =~ "plan_changed"
    {:noreply, s} = TopicOps.handle_event("open", %{"kind" => "undo_move"}, socket("t1"))
    assert s.assigns.error =~ "nothing_to_undo"
  end
end
