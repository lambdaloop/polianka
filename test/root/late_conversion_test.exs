defmodule Polianka.Root.LateConversionTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.LateConversion, as: L

  @now 1_800_000_000_000
  defp iso(ms), do: DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601()

  defp ask(o),
    do:
      Map.merge(
        %{
          "id" => "A1",
          "session" => "s1",
          "kind" => "question",
          "status" => "open",
          "takeaway" => "pick db",
          "options" => [%{"id" => "a", "label" => "sqlite"}, %{"id" => "b"}],
          "recommended" => "a",
          "created_at" => iso(@now - 700_000)
        },
        o
      )

  test "a card routed to the topic manager is never answered by the ten-minute timeout" do
    p =
      L.plan(
        [
          ask(%{"id" => "M1", "route" => "manager", "irreversible_class" => "publish", "auto_assume" => nil}),
          ask(%{"id" => "M2", "route" => "manager"})
        ],
        now: @now
      )

    assert p.events == []
    assert p.delivers == []
  end

  test "an access or action card is never answered by the timeout, whatever its fields say" do
    p =
      L.plan(
        [
          ask(%{"id" => "C1", "access" => %{"op" => "request", "route" => "manager"}}),
          ask(%{"id" => "C2", "gate" => "deploy"}),
          ask(%{"id" => "C3", "action" => "hub_action"}),
          ask(%{"id" => "C4", "route" => "lili", "auto_assume" => true}),
          ask(%{"id" => "C5", "irreversible_class" => "delete", "auto_assume" => true})
        ],
        now: @now
      )

    assert p.events == []
    assert p.delivers == []
  end

  test "timeout away converts old reversible asks with a recommendation" do
    p =
      L.plan(
        [
          ask(%{}),
          ask(%{"id" => "A2", "created_at" => iso(@now - 1000)}),
          ask(%{"id" => "A3", "irreversible_class" => "deploy"}),
          ask(%{"id" => "A4", "recommended" => nil}),
          ask(%{"id" => "A5", "auto_assume" => false})
        ],
        now: @now
      )

    assert [
             {"ledger.appended", "s1", %{"entry" => %{"type" => "assumption"}}},
             {"assumption.made", "s1", %{"why" => %{"rule" => "ask:timeout"}}},
             {"ask.answered", "s1", %{"ask" => "A1", "answer" => %{"option" => "a"}}}
           ] = p.events

    assert [{"s1", text}] = p.delivers
    assert text =~ "option a (sqlite)"
  end

  test "forced away ignores age; multi-question asks answer each" do
    q =
      ask(%{
        "created_at" => iso(@now),
        "questions" => [
          %{"id" => "q1", "question" => "x?", "recommended" => ["a"], "options" => []},
          %{"id" => "q2", "question" => "y?", "multi" => true, "recommended" => ["b", "c"], "options" => []}
        ]
      })

    p = L.plan([q], now: @now, forced: true)
    assert length(p.events) == 5
    {"ask.answered", _, %{"answer" => %{"answers" => ans}}} = List.last(p.events)
    assert ans["q2"]["options"] == ["b", "c"]
    assert match?({_, _, %{"why" => %{"rule" => "presence:forced_away"}}}, Enum.at(p.events, 1))
    assert L.plan([q], now: @now).events == []
  end

  test "a non-blocking mid-work ask with a recommendation goes ahead as an assumption after 10 min" do
    p = L.plan([ask(%{"id" => "N1", "blocking" => false, "meanwhile" => "carry on with sqlite"})], now: @now)

    assert [
             {"ledger.appended", "s1", %{"entry" => %{"type" => "assumption"}}},
             {"assumption.made", "s1", _},
             {"ask.answered", "s1", %{"ask" => "N1", "answer" => %{"option" => "a"}}}
           ] = p.events
  end
end
