defmodule Polianka.Projection.CardsTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, p, ts \\ "2026-12-01T00:00:00Z"),
    do: %{
      "id" => "e-#{type}-#{:erlang.unique_integer([:positive])}",
      "topic" => "t",
      "seq" => 1,
      "type" => type,
      "class" => "behavior",
      "origin" => "core",
      "ts" => ts,
      "payload" => Map.put(p, "sid", "s1")
    }

  defp fold(evs), do: Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))

  test "brief edit, approach switch, picture and choice with pick fold into one row" do
    st =
      fold([
        ev("card.brief_set", %{"text" => "Find the slow query", "why" => "start"}),
        ev("card.approach_set", %{"trying" => "add an index", "next" => "measure"}),
        ev("card.approach_set", %{"how" => "EXPLAIN ANALYZE"}),
        ev("card.approach_switched", %{"was" => "add an index", "now" => "cache", "why" => "index did not help"}),
        ev("card.picture_set", %{"blob" => "sha256:a", "caption" => "first"}),
        ev("card.picture_set", %{"blob" => "sha256:b", "caption" => "second"}),
        ev("card.choice_added", %{
          "cid" => "ch1",
          "text" => "cache size",
          "options" => ["1GB", "4GB"],
          "chosen" => "1GB",
          "why" => "memory"
        }),
        ev("card.choice_picked", %{"cid" => "ch1", "option" => "4GB", "by" => "lili"}),
        ev(
          "card.brief_set",
          %{"text" => "Make the page fast", "why" => "wider", "by" => "lili"},
          "2026-12-02T00:00:00Z"
        ),
        ev("card.related_set", %{"related" => ["s2", "s2", 3, "s3"]})
      ])

    assert [row] = Projection.rows(st, "session_cards")
    assert row["sid"] == "s1" and row["topic"] == "t"
    assert row["brief"] == "Make the page fast"
    assert [%{"by" => "lili", "why" => "wider"}, %{"by" => "agent"}] = row["briefs"]
    assert row["approach"] == %{"trying" => "add an index", "next" => "measure", "how" => "EXPLAIN ANALYZE"}
    assert [%{"was" => "add an index", "now" => "cache", "why" => "index did not help"}] = row["switches"]
    assert row["picture"]["blob"] == "sha256:b"
    assert [%{"blob" => "sha256:a"}] = row["pictures"]
    assert [%{"cid" => "ch1", "chosen" => "1GB", "picked" => %{"option" => "4GB", "by" => "lili"}}] = row["choices"]
    assert row["related"] == ["s2", "s3"]
  end

  test "an event without a session id changes nothing" do
    st = Projection.apply(Projection.new(), put_in(ev("card.brief_set", %{"text" => "x"}), ["payload", "sid"], nil))
    assert Projection.rows(st, "session_cards") == []
  end
end
