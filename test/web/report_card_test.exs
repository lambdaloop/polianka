defmodule PoliankaWeb.ReportCardTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.{ReportCard, Read.Timeline, ReportLive.Model}

  @rep %{"session" => "s1", "name" => "builder", "reason" => "done", "at" => "2026-11-22T16:00:00Z",
         "duration_s" => 754, "cost_usd" => 1.234,
         "takeaway" => "Jobs list is calm now\n\n- running only\n- **finished** folded",
         "report" => %{"commits" => [%{"sha" => "abcdef123", "msg" => "calm list"}], "next" => ["deploy"]}}

  test "view: title, markdown rest, chips, lists" do
    v = ReportCard.view(@rep)
    assert v.title == "Jobs list is calm now"
    assert v.rest =~ "running only"
    assert v.dur == "13m" and v.cost == "$1.23"
    assert v.commits == ["abcdef1 calm list"] and v.next == ["deploy"]
    refute v.long
  end

  test "a long one-line takeaway splits at its first sentence" do
    tk = "The count was wrong because the host dropped fresh rows. " <> String.duplicate("More detail here. ", 12)
    {t, rest} = ReportCard.split(tk)
    assert t == "The count was wrong because the host dropped fresh rows."
    assert rest =~ "More detail"
  end

  test "rcard renders title, chips, markdown and the full-report link" do
    html = render_component(&ReportCard.rcard/1, r: @rep, id: "rc1")
    assert html =~ ~s(class="rc-t") and html =~ "Jobs list is calm now"
    assert html =~ "⏱ 13m" and html =~ "$1.23"
    assert html =~ "<strong>finished</strong>"
    assert html =~ ~s(href="/n/s1/report")
    assert html =~ "abcdef1 calm list"
  end

  test "report_rows drops reports that repeat a post of the same session" do
    posts = [%{"node" => "s1", "takeaway" => "Jobs list is calm now"}, %{"node" => "s2", "takeaway" => "Other"}]
    other = Map.put(@rep, "takeaway", "Something else entirely")
    assert Timeline.report_rows("s1", [@rep, other, %{"takeaway" => ""}], posts) == [other]
  end

  test "non-root timeline gets report cards, deduped" do
    cards = Timeline.build_cards("s1", false, %{asks: [], grants: [], sessions: [], reports: [@rep], posts: []}, fn _ -> "builder" end)
    assert [%{_card: :report, ts: "2026-11-22T16:00:00Z"}] = cards
  end

  describe "manager chat items" do
    @posts [%{"id" => "p1", "node" => "s1", "level" => "milestone", "takeaway" => "Shipped A", "text" => "```mermaid\ngraph TB\nA-->B\n```", "created_at" => "2026-11-22T15:00:00Z"},
            %{"id" => "p2", "node" => "s1", "level" => "fyi", "takeaway" => "noise", "created_at" => "2026-11-22T15:01:00Z"},
            %{"id" => "p3", "node" => "s2", "level" => "fyi", "takeaway" => "key claim post", "created_at" => "2026-11-22T15:02:00Z"},
            %{"id" => "p4", "node" => "s2", "level" => "fyi", "takeaway" => "minor", "text" => "detail", "created_at" => "2026-11-22T15:03:00Z"}]
    @results [%{"id" => "r1", "post" => "p3", "node" => "s2", "claim" => "Count 0/20 → 20/20", "key" => 1, "status" => "accepted",
                "metrics" => %{"exact" => %{"value" => 20, "better" => "higher"}}, "created_at" => "2026-11-22T15:02:00Z"},
              %{"id" => "r2", "post" => "p4", "node" => "s2", "claim" => "Minor finding", "key" => 0, "status" => "accepted", "created_at" => "2026-11-22T15:03:00Z"},
              %{"id" => "r0", "post" => "p4", "node" => "s2", "claim" => "old", "status" => "superseded", "created_at" => "2026-11-22T14:00:00Z"}]
    @atts [%{"post" => "p1", "idx" => 0, "blob" => "sha256:" <> String.duplicate("a", 64), "kind" => "image", "mime" => "image/png", "caption" => "shot"}]

    test "milestones and live results only; fyi posts stay out" do
      items = Model.chat_items(@posts, @results, @atts)
      assert Enum.sort(Enum.map(items, & &1.id)) == ["p1", "r1", "r2"]
      assert Enum.find(items, &(&1.id == "r1")).node == "s2"
    end

    test "root timeline places them as :item cards with the session name" do
      items = Model.chat_items(@posts, @results, @atts)
      names = %{"s1" => "builder", "s2" => "tester"}
      cards = Timeline.build_cards("root", true, %{asks: [], grants: [], sessions: [], items: items}, &names[&1])
      assert Enum.map(cards, &{&1._card, &1.row.id, &1.from}) == [{:item, "p1", "builder"}, {:item, "r1", "tester"}, {:item, "r2", "tester"}]
    end

    test "key result and milestone render full, other results fold" do
      items = Map.new(Model.chat_items(@posts, @results, @atts), &{&1.id, &1})
      ms = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: items["p1"], from: "builder")
      assert ms =~ "Milestone" and ms =~ "builder" and ms =~ ~s(href="/n/s1/report")
      assert ms =~ "data-lightbox" and ms =~ "data-mermaid"
      key = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: items["r1"], from: "tester")
      assert key =~ "citem" and key =~ "key" and key =~ "Key result" and key =~ ~s(href="/r/r1") and key =~ "f-met"
      refute key =~ "ci-more"
      minor = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: items["r2"], from: "tester")
      assert minor =~ "ci-more" and minor =~ "Minor finding"
      refute minor =~ "phx-click"
    end
  end
end
