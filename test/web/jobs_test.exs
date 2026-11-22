defmodule PoliankaWeb.JobsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Phoenix.Component, only: [sigil_H: 2]
  alias PoliankaWeb.Read.Jobs
  alias PoliankaWeb.Components.Jobs, as: JC

  @now 1_800_000_000
  defp iso(t), do: t |> DateTime.from_unix!() |> DateTime.to_iso8601()

  @sessions [%{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"},
             %{"id" => "n2", "name" => "gone", "topic" => "t1", "status" => "stopped"}]

  defp watches, do: [
    %{"id" => "w1", "owner" => "n1", "name" => "train", "state" => "armed", "pct" => 42.4},
    %{"id" => "w2", "owner" => "n1", "name" => "old", "state" => "done", "ended_at" => iso(@now - 10)}
  ]

  defp subs, do: [
    %{"id" => "swarm:abc", "node" => "n1", "kind" => "agent", "name" => "worker-1", "status" => "running",
      "task" => "fix the bug\nmore", "started_at" => iso(@now - 125), "cost_usd" => 0.5},
    %{"id" => "bg:7", "node" => "n1", "kind" => "task", "name" => "pytest", "status" => "running"},
    %{"id" => "swarm:old", "node" => "n1", "kind" => "agent", "name" => "done-w", "status" => "done"},
    %{"id" => "swarm:del", "node" => "n1", "kind" => "agent", "name" => "del", "status" => "running", "deleted" => 1},
    %{"id" => "swarm:x", "node" => "n2", "kind" => "agent", "name" => "orphan", "status" => "running"}
  ]

  test "badge counts live watch + swarm worker + bg task, not ended/deleted/ended-session rows" do
    b = Jobs.badges(@sessions, true, watches(), subs(), @now)
    assert Map.keys(b) == ["n1"]
    %{n: 3, head: head, tip: tip} = b["n1"]
    assert head == "1 watch, 1 sub-agent, 1 bg task running"
    assert tip =~ "⧗ train — running 42%"
    assert tip =~ "⧗ worker-1 — running"
    assert tip =~ "⧗ pytest — running"
    refute tip =~ "done-w"
    refute tip =~ "old"
  end

  test "offline topic runs nothing, idle worker counts" do
    assert Jobs.badges(@sessions, false, [], subs(), @now) == %{}
    s = [%{"id" => "i", "node" => "n1", "kind" => "agent", "name" => "w", "status" => "idle"}]
    assert %{"n1" => %{n: 1}} = Jobs.badges(@sessions, true, [], s, @now)
  end

  test "tooltip folds after 8 lines" do
    s = for i <- 1..12, do: %{"id" => "s#{i}", "node" => "n1", "kind" => "agent", "name" => "a#{i}", "status" => "running"}
    tip = Jobs.badges(@sessions, true, [], s, @now)["n1"].tip
    assert tip =~ "12 sub-agents running"
    assert tip =~ "… +4 more"
    assert length(String.split(tip, "\n")) == 10
  end

  test "popover renders watches and sub rows" do
    j = Jobs.session_jobs("n1", @sessions, true, watches(), subs(), @now)
    assigns = %{j: j}
    html = rendered_to_string(~H"<JC.pop jobs={@j} />")
    assert html =~ "Jobs of"
    assert html =~ "1 watch, 1 sub-agent, 1 bg task running"
    assert html =~ "train"
    assert html =~ "worker-1"
    assert html =~ "⚙ pytest"
    assert html =~ "2m 05s"
    assert html =~ "fix the bug"
    assert html =~ "$0.50"
    refute html =~ "del"
    m = rendered_to_string(~H|<JC.marker badge={@j.badge} nid="n1" name="lead" />|)
    assert m =~ "data-jobs-pop=\"n1\""
    assert m =~ "⧗"
    c = rendered_to_string(~H|<JC.chip badge={@j.badge} nid="n1" />|)
    assert c =~ ~s(<span class="jn">3</span>)
    assert rendered_to_string(~H|<JC.marker badge={nil} nid="n1" />|) =~ ~r/^\s*$/
  end
end
