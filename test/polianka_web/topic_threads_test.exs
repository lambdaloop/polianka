defmodule PoliankaWeb.TopicThreadsTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.TopicLive.{Overview, Threads}

  defp s(id, name, at, extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => id,
          "name" => name,
          "parent" => "m",
          "status" => "complete",
          "created_at" => at,
          "last_activity_at" => at
        },
        extra
      )

  test "prefix, task mention, parent and explicit thread link sessions; manager left out" do
    ss = [
      s("m", "manager", "2026-01-01T00:00:00Z"),
      s("a", "report-design", "2026-01-02T00:00:00Z"),
      s("b", "report-design-b", "2026-01-03T00:00:00Z"),
      s("c", "claim-card", "2026-01-04T00:00:00Z", %{"task_excerpt" => "Build what report-design found"}),
      s("d", "helper", "2026-01-05T00:00:00Z", %{"parent" => "c", "status" => "working"}),
      s("e", "other", "2026-01-06T00:00:00Z"),
      s("f", "later", "2026-01-07T00:00:00Z", %{"thread" => "other"})
    ]

    th = Threads.build(ss, "m")
    groups = Map.new(th, &{&1.id, Enum.map(&1.sessions, fn x -> x["id"] end) |> Enum.sort()})
    assert groups == %{"a" => ~w(a b c d), "e" => ~w(e f)}
    assert hd(th).id == "e"
    assert Enum.find(th, &(&1.id == "a")).state == :running
  end

  test "names never blank and complete counts as done" do
    assert Threads.name(%{"id" => "s_0123456789", "title" => "", "name" => nil}) == "session 456789"
    assert PoliankaWeb.TopicLive.state_word("complete") == "Done"
  end

  test "older versions of a proposal fold into the newest" do
    it = fn id, at ->
      %{
        "id" => id,
        "state" => "open",
        "source_type" => "proposal",
        "subkind" => "proposal:build_suggestion",
        "node" => "a",
        "topic" => "t",
        "created_at" => at,
        "takeaway" => id
      }
    end

    w = Overview.waits([it.("old", "1"), it.("new", "2")], %{"a" => "report"})
    assert [%{id: "new", older: 1, kind: "build suggestion"}] = w
    assert [%{"id" => "new"}] = Overview.latest_versions([it.("old", "1"), it.("new", "2")])
  end
end
