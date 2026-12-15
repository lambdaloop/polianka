defmodule PoliankaWeb.AttentionPagesTest do
  @moduledoc "The attention pages' models: needs split, activity payload, nav."
  use ExUnit.Case, async: true

  alias PoliankaWeb.Attention.{Activity, Needs, Nav}

  @now 1_800_000_000

  defp sess(id, over \\ %{}) do
    Map.merge(
      %{
        id: id,
        key: id,
        kind: "session",
        name: id,
        href: "/n/#{id}",
        status: "idle",
        done: false,
        opened: 0,
        now: nil,
        kids: []
      },
      over
    )
  end

  defp side(nodes),
    do: [%{id: "t1", name: "alpha", kids: nodes, manager: "m1"}, %{id: "t2", name: "beta", kids: [], manager: nil}]

  describe "Needs.split/1" do
    test "approvals with an allow option stay quick, irreversible ones are not in the list" do
      allow = %{"id" => "allow", "label" => "Allow"}
      ok = %{"ask" => %{"id" => "a1", "options" => [allow], "kind" => "permission"}}
      risky = %{"ask" => %{"id" => "a2", "options" => [allow], "irreversible_class" => "publish"}}
      d = %{"ask" => %{"id" => "d1", "options" => [%{"id" => "x", "label" => "X"}]}}
      r = Needs.split(%{decide: [d], approve: [ok, risky]})
      assert length(r.decide) == 1
      refute Enum.any?(r.approve, &(&1["ask"]["id"] == "a2"))
    end
  end

  describe "Activity.payload/3" do
    test "indexes sessions, names managers and puts unknown ones under other" do
      s = side([sess("a")])
      visits = [[100, 30, "a"], [200, 40, "m1"], [300, 5, "zzzzzzzzzzzz"], [400, 20, "a"]]
      p = Activity.payload(s, visits, @now)
      assert p.v == [[100, 30, 0], [200, 40, 1], [300, 5, 2], [400, 20, 0]]
      assert p.s == [["alpha", "a", false], ["alpha", "alpha manager", true], ["other", "zzzzzzzz", false]]
      assert Activity.json(p) =~ ~s("now":#{@now})
      refute Activity.json(%{x: "</script>"}) =~ "</"
    end

    test "drops visits that start after now and cuts a running one at now" do
      s = side([sess("a")])
      visits = [[@now - 100, 30, "a"], [@now - 10, 30, "a"], [@now + 50, 30, "m1"]]
      p = Activity.payload(s, visits, @now)
      assert p.v == [[@now - 100, 30, 0], [@now - 10, 10, 0]]
      assert p.s == [["alpha", "a", false]]
      assert p.now == @now
    end
  end

  describe "Nav.bar/1" do
    test "four tabs (Table last, no Findings or Loose ends), the active one marked, a count only on Needs you" do
      html = Phoenix.LiveViewTest.rendered_to_string(Nav.bar(%{active: :activity, needs: 4, __changed__: nil}))

      assert Enum.map(Nav.tabs(), &elem(&1, 2)) == [
               "Sessions",
               "Needs you",
               "Activity",
               "Table"
             ]

      assert html =~ ~r/class="on"[^>]*data-tab="activity"/
      assert html =~ "<i>4</i>"
      refute Phoenix.LiveViewTest.rendered_to_string(Nav.bar(%{active: :activity, needs: 0, __changed__: nil})) =~ "<i>"
    end
  end
end
