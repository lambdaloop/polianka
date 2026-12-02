defmodule Polianka.Access.TimelineTest do
  use ExUnit.Case, async: true

  alias Polianka.Access.Timeline

  defp ev(type, ts, payload, node \\ "s1"),
    do: %{"type" => type, "ts" => ts, "node" => node, "payload" => payload, "seq" => ts}

  @ask %{
    "id" => "a1",
    "irreversible_class" => "access",
    "access" => %{"op" => "request", "session" => "s1", "add" => %{"write" => ["/data/x"]}, "route" => "manager"}
  }

  test "walks request, card, answer, applied, bound, first erofs in order" do
    events = [
      ev("audit.auto", "09", %{
        "action" => "access.erofs",
        "session" => "s1",
        "why" => %{"summary" => "second", "by" => "rule"}
      }),
      ev("audit.auto", "08", %{
        "action" => "access.erofs",
        "session" => "s1",
        "why" => %{"summary" => "first", "by" => "rule"}
      }),
      ev("audit.auto", "07", %{
        "action" => "access.bound",
        "session" => "s1",
        "why" => %{"summary" => "bound", "by" => "rule"}
      }),
      ev("session.access_changed", "06", %{"via" => "intent", "widened" => true, "actor" => "manager"}),
      ev("ask.answered", "05", %{"ask" => "a1", "answer" => %{"actor" => "manager", "option" => "allow"}}, "m"),
      ev("ask.created", "04", @ask, "m")
    ]

    stages = events |> Timeline.build("s1") |> Enum.map(& &1["stage"])
    assert stages == ~w(request card answer applied bound erofs)

    assert [%{"text" => "first"}] =
             for(r <- Timeline.build(events, "s1"), r["stage"] == "erofs", do: %{"text" => r["text"]})
  end

  test "other sessions and unrelated asks are left out" do
    other = put_in(@ask, ["access", "session"], "s2") |> Map.put("id", "a2")

    events = [
      ev("ask.created", "01", other, "m"),
      ev("ask.answered", "02", %{"ask" => "a2", "answer" => %{"actor" => "human"}}, "m"),
      ev("session.access_changed", "03", %{}, "s2"),
      ev("audit.auto", "04", %{"action" => "access.failed", "session" => "s2"}, "s2"),
      ev("audit.auto", "05", %{"action" => "other", "session" => "s1"})
    ]

    assert Timeline.build(events, "s1") == []
  end

  test "a delegated answer and a failed apply show up" do
    events = [
      ev("ask.created", "01", @ask, "m"),
      ev(
        "approval.delegated",
        "02",
        %{"ask" => "a1", "delegated_by" => "d1", "option" => "allow", "session" => "s1"},
        "m"
      ),
      ev("audit.auto", "03", %{
        "action" => "access.failed",
        "session" => "s1",
        "why" => %{"summary" => "no such session", "by" => "rule"}
      })
    ]

    assert Enum.map(Timeline.build(events, "s1"), & &1["stage"]) == ~w(request card answer failed)
  end
end
