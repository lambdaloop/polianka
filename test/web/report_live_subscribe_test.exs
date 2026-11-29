defmodule PoliankaWeb.ReportLiveSubscribeTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.ReportLive

  defp socket(report) do
    %Phoenix.LiveView.Socket{
      transport_pid: self(),
      assigns: %{__changed__: %{}, nid: "s_rl_sub", seen: %{}, report: report, flash: %{}}
    }
  end

  defp subscribed?(tid), do: self() in Enum.map(Registry.lookup(Polianka.PubSub, "topic:" <> tid), &elem(&1, 0))

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  test "a page opened before the report names its topic subscribes once the fresh read does" do
    refute subscribed?("t_rl_sub")
    report = %{topic: "t_rl_sub", report: nil, blocks: [], node: %{"id" => "s_rl_sub"}}

    {:noreply, s} = ReportLive.handle_async(:fresh, {:ok, {:ok, report}}, socket(nil))
    assert subscribed?("t_rl_sub")
    assert s.assigns.sub_tid == "t_rl_sub"

    # a later refresh does not subscribe again
    {:noreply, _} = ReportLive.handle_async(:fresh, {:ok, {:ok, report}}, s)
    assert length(Registry.lookup(Polianka.PubSub, "topic:t_rl_sub")) == 1
  end

  test "Mark complete on a report card opens the complete dialog for that session" do
    own = %{"id" => "s_rl_sub", "name" => "the one"}
    s = %{socket(nil) | assigns: Map.merge(socket(nil).assigns, %{s: own, completing: nil})}

    {:noreply, s1} = ReportLive.handle_event("complete", %{"node" => "s_rl_sub"}, s)
    assert s1.assigns.completing == own

    {:noreply, s2} = ReportLive.handle_event("complete", %{"node" => "s_other"}, s)
    assert s2.assigns.completing == %{"id" => "s_other", "name" => "s_other"}
  end
end
