defmodule PoliankaWeb.AttentionPagesTest do
  @moduledoc "The attention pages' models: loose ends order and exclusions, typed words, needs split, activity payload, findings rows, nav."
  use ExUnit.Case, async: true

  alias PoliankaWeb.Attention.{Activity, Findings, Loose, Needs, Nav, Typed}

  @now 1_800_000_000
  @day 86_400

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
        declared_done: false,
        opened: 0,
        now: nil,
        kids: []
      },
      over
    )
  end

  defp side(nodes),
    do: [%{id: "t1", name: "alpha", kids: nodes, manager: "m1"}, %{id: "t2", name: "beta", kids: [], manager: nil}]

  describe "Loose.build/2" do
    test "leaves out completed and never-opened sessions, lists finished ones apart" do
      nodes = [
        sess("a"),
        sess("done", %{done: true, status: "complete"}),
        sess("never"),
        sess("fin", %{declared_done: true})
      ]

      visits = [[@now - 5 * @day, 600, "a"], [@now - 2 * @day, 60, "fin"]]
      m = Loose.build(side(nodes), now: @now, visits: visits, typed: %{})
      assert Enum.map(m.loose, & &1.id) == ["a"]
      assert Enum.map(m.finished, & &1.id) == ["fin"]
      assert Enum.map(m.never, & &1.id) == ["never"]
    end

    test "orders stale first, then by time put in, typed above only looked" do
      nodes = [sess("fresh"), sess("old_short"), sess("old_long"), sess("old_typed")]

      visits = [
        [@now - 100, 9_000, "fresh"],
        [@now - 3 * @day, 60, "old_short"],
        [@now - 3 * @day, 600, "old_long"],
        [@now - 3 * @day, 60, "old_typed"]
      ]

      m =
        Loose.build(side(nodes), now: @now, visits: visits, typed: %{"old_typed" => %{text: "hi", at: @now - 3 * @day}})

      assert Enum.map(m.loose, & &1.id) == ["old_typed", "old_long", "old_short", "fresh"]
      assert hd(m.loose).typed_msg.text == "hi"
    end

    test "falls back to the old opened time when there are no visits, and filters by topic" do
      nodes = [sess("a", %{opened: (@now - 2 * @day) * 1_000_000})]
      m = Loose.build(side(nodes), now: @now, visits: [], typed: %{})
      assert [%{id: "a", last: last}] = m.loose
      assert last == @now - 2 * @day
      assert Loose.build(side(nodes), now: @now, visits: [], typed: %{}, topic: "t2").loose == []
    end

    test "age words" do
      assert Loose.age(nil, @now) == "never opened"
      assert Loose.age(@now - 10, @now) == "just now"
      assert Loose.age(@now - 5 * 3600, @now) == "5 h ago"
      assert Loose.age(@now - 3 * @day, @now) == "3 d ago"
    end
  end

  describe "Typed" do
    test "strips the Lili header and ignores hub-written messages" do
      assert Typed.strip("[Lili · 2026-11-28 02:09Z]\nplease check") == "please check"
      assert Typed.strip("plain words") == "plain words"
      assert Typed.typed(%{"body" => %{"text" => "[polianka task] x"}}) == nil

      assert Typed.typed(%{"body" => %{"text" => "[2026-11-28T03:59:53.006Z] [polianka] message from jcode: hi"}}) ==
               nil

      assert Typed.typed(%{"body" => %{"text" => "<system-reminder>\nSession Context"}}) == nil
      assert %{text: "hello"} = Typed.typed(%{"body" => %{"text" => "[Lili · 2026-11-28 02:09Z] hello"}, "ts" => @now})
    end
  end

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

  describe "Findings.rows/1" do
    test "one row per session with a report, ruled-out claims kept under it" do
      ov = %{
        sessions: [
          %{"id" => "s1", "name" => "one", "status" => "working", "last_activity_at" => "2026-11-28T01:00:00Z"},
          %{"id" => "s2", "name" => "two", "status" => "complete", "last_activity_at" => "2026-11-27T01:00:00Z"},
          %{"id" => "s3", "name" => "silent", "status" => "working"}
        ],
        results: [],
        posts: [],
        attachments: [],
        reports: [
          %{"session" => "s1", "title" => "Found a thing", "updated_at" => "2026-11-28T01:30:00Z"},
          %{"session" => "s2", "result" => "Second result\nmore", "updated_at" => "2026-11-27T02:00:00Z"}
        ]
      }

      rows = Findings.rows(ov)
      assert Enum.map(rows, & &1.nid) == ["s1", "s2"]
      assert [%{open: true, headline: "Found a thing"}, %{open: false, headline: "Second result"}] = rows
      assert Findings.day("2026-11-28T01:00:00Z") == "Sat, Nov 28"
      assert Findings.day(nil) == "Earlier"
    end
  end

  describe "Findings.rows/1 with claims" do
    test "the thumbnail is the first figure, the headline the first standing claim, ruled-out ones are listed" do
      res = fn id, claim, at, detail, post ->
        %{
          "id" => id,
          "node" => "s1",
          "claim" => claim,
          "created_at" => at,
          "post" => post,
          "detail" => detail,
          "status" => "accepted"
        }
      end

      ov = %{
        sessions: [
          %{"id" => "s1", "name" => "one", "status" => "working", "last_activity_at" => "2026-11-28T01:00:00Z"}
        ],
        results: [
          res.("r1", "First claim.", "2026-11-26T01:00:00Z", %{}, "p1"),
          res.("r2", "Newer claim.", "2026-11-27T01:00:00Z", %{}, "p2"),
          res.("r3", "Dead end idea.", "2026-11-28T01:00:00Z", %{"state" => "ruled_out", "reason" => "too slow"}, nil)
        ],
        posts: [%{"id" => "p1"}, %{"id" => "p2"}],
        attachments: [
          %{"post" => "p1", "blob" => "b_first", "mime" => "image/png", "idx" => 0},
          %{"post" => "p2", "blob" => "b_second", "mime" => "image/png", "idx" => 0}
        ],
        reports: []
      }

      assert [row] = Findings.rows(ov)
      assert row.headline == "First claim."
      assert row.thumb.src =~ "b_first"
      assert row.ruled_out == [%{title: "Dead end idea.", reason: "too slow"}]
      assert Enum.map(row.claims, & &1.id) == ["r3", "r2", "r1"]
    end
  end

  describe "Nav.bar/1" do
    test "six tabs (Table last), the active one marked, a count only on Needs you" do
      html = Phoenix.LiveViewTest.rendered_to_string(Nav.bar(%{active: :loose, needs: 4, __changed__: nil}))

      assert Enum.map(Nav.tabs(), &elem(&1, 2)) == [
               "Sessions",
               "Needs you",
               "Findings",
               "Loose ends",
               "Activity",
               "Table"
             ]

      assert html =~ ~r/class="on"[^>]*data-tab="loose"/
      assert html =~ "<i>4</i>"
      refute Phoenix.LiveViewTest.rendered_to_string(Nav.bar(%{active: :loose, needs: 0, __changed__: nil})) =~ "<i>"
    end
  end
end
