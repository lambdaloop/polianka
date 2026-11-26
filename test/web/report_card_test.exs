defmodule PoliankaWeb.ReportCardTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.{ReportCard, Read.Timeline, ReportLive.Model}

  @rep %{
    "session" => "s1",
    "name" => "builder",
    "reason" => "done",
    "at" => "2026-11-22T16:00:00Z",
    "duration_s" => 754,
    "cost_usd" => 1.234,
    "takeaway" => "Jobs list is calm now\n\n- running only\n- **finished** folded",
    "report" => %{"commits" => [%{"sha" => "abcdef123", "msg" => "calm list"}], "next" => ["deploy"]}
  }

  test "view: title, markdown rest, chips, lists" do
    v = ReportCard.view(@rep)
    assert v.title == "Jobs list is calm now"
    assert v.rest =~ "running only"
    assert v.dur == "13m" and v.cost == "$1.23"
    assert v.commits == ["abcdef1 calm list"] and v.next == ["deploy"]
  end

  test "a long one-line takeaway splits at its first sentence" do
    tk = "The count was wrong because the host dropped fresh rows. " <> String.duplicate("More detail here. ", 12)
    {t, rest} = ReportCard.split(tk)
    assert t == "The count was wrong because the host dropped fresh rows."
    assert rest =~ "More detail"
  end

  test "a report becomes a quiet feed item that opens the popup" do
    it = ReportCard.item(@rep)
    assert it.kind == "report" and it.takeaway == "Jobs list is calm now" and it.node == "s1"
    assert it.id == ReportCard.item(@rep).id and String.starts_with?(it.id, "rep-")
    line = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: it, from: "builder")

    assert line =~ "f-rep" and line =~ ~s(phx-click="pop") and line =~ ~s(phx-value-id="#{it.id}") and
             line =~ ~s(phx-value-s="s1")

    assert line =~ "13m" and line =~ "$1.23" and line =~ "builder"
    assert line =~ "f-xw" and line =~ "f-rx" and line =~ "x-open"
    pop = render_component(&PoliankaWeb.ReportLive.Components.popcard/1, it: it)
    assert pop =~ "Jobs list is calm now" and pop =~ "<strong>finished</strong>" and pop =~ "abcdef1 calm list"
    assert pop =~ "⏱ 13m" and pop =~ ~s(href="/n/s1/report")
  end

  test "CardPop: pop, page through the page's cards in time order, close" do
    items = [
      %{
        id: "r1",
        kind: "result",
        level: "key",
        key: true,
        at: "2026-11-22T15:00:00Z",
        takeaway: "Key",
        text: nil,
        figures: [],
        tables: [],
        files: [],
        docs: [],
        status: nil,
        older_items: [],
        supersedes: 0,
        metrics: [],
        confidence: nil,
        vids: [],
        imgs: [],
        thumb: nil,
        new: false,
        deployed: nil,
        node: "s2"
      }
    ]

    cards = [%{_card: :report, row: @rep}, %{_card: :item, row: hd(items)}, %{_card: :ask, row: %{}}]
    rid = ReportCard.item(@rep).id
    assert Enum.map(PoliankaWeb.CardPop.seq(cards), & &1.id) == ["r1", rid]
    s = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, cards: cards, card_pop: nil, card_extra: nil}}
    {:halt, s} = PoliankaWeb.CardPop.event("pop", %{"id" => "r1"}, s)
    assert s.assigns.card_pop == "r1"
    {:halt, s} = PoliankaWeb.CardPop.event("popkey", %{"key" => "ArrowRight"}, s)
    assert s.assigns.card_pop == rid
    html = render_component(&PoliankaWeb.CardPop.popup/1, cards: cards, pop: rid, extra: nil)
    assert html =~ ~s(data-open="#{rid}") and html =~ "2 / 2" and html =~ "p-card"
    {:halt, s} = PoliankaWeb.CardPop.event("popclose", %{}, s)
    assert s.assigns.card_pop == nil
    assert {:cont, _} = PoliankaWeb.CardPop.event("send", %{}, s)
    {:halt, s2} = PoliankaWeb.CardPop.event("pop", %{"id" => "nope"}, s)
    assert s2.assigns.card_pop == nil
  end

  test "report_rows drops reports that repeat a post of the same session" do
    posts = [%{"node" => "s1", "takeaway" => "Jobs list is calm now"}, %{"node" => "s2", "takeaway" => "Other"}]
    other = Map.put(@rep, "takeaway", "Something else entirely")
    assert Timeline.report_rows("s1", [@rep, other, %{"takeaway" => ""}], posts) == [other]
  end

  test "non-root timeline gets report cards, deduped" do
    cards =
      Timeline.build_cards("s1", false, %{asks: [], grants: [], sessions: [], reports: [@rep], posts: []}, fn _ ->
        "builder"
      end)

    assert [%{_card: :report, ts: "2026-11-22T16:00:00Z"}] = cards
  end

  describe "manager chat items" do
    @posts [
      %{
        "id" => "p1",
        "node" => "s1",
        "level" => "milestone",
        "takeaway" => "Shipped A",
        "text" => "```mermaid\ngraph TB\nA-->B\n```",
        "created_at" => "2026-11-22T15:00:00Z"
      },
      %{"id" => "p2", "node" => "s1", "level" => "fyi", "takeaway" => "noise", "created_at" => "2026-11-22T15:01:00Z"},
      %{
        "id" => "p3",
        "node" => "s2",
        "level" => "fyi",
        "takeaway" => "key claim post",
        "created_at" => "2026-11-22T15:02:00Z"
      },
      %{
        "id" => "p4",
        "node" => "s2",
        "level" => "fyi",
        "takeaway" => "minor",
        "text" => "detail",
        "created_at" => "2026-11-22T15:03:00Z"
      }
    ]
    @results [
      %{
        "id" => "r1",
        "post" => "p3",
        "node" => "s2",
        "claim" => "Count 0/20 → 20/20",
        "key" => 1,
        "status" => "accepted",
        "metrics" => %{"exact" => %{"value" => 20, "better" => "higher"}},
        "created_at" => "2026-11-22T15:02:00Z"
      },
      %{
        "id" => "r2",
        "post" => "p4",
        "node" => "s2",
        "claim" => "Minor finding",
        "key" => 0,
        "status" => "accepted",
        "created_at" => "2026-11-22T15:03:00Z"
      },
      %{
        "id" => "r0",
        "post" => "p4",
        "node" => "s2",
        "claim" => "old",
        "status" => "superseded",
        "created_at" => "2026-11-22T14:00:00Z"
      }
    ]
    @atts [
      %{
        "post" => "p1",
        "idx" => 0,
        "blob" => "sha256:" <> String.duplicate("a", 64),
        "kind" => "image",
        "mime" => "image/png",
        "caption" => "shot"
      }
    ]

    test "posts with an attachment (old milestones too) and key results only; fyi posts and minor results stay out" do
      items = Model.chat_items(@posts, @results, @atts)
      assert Enum.sort(Enum.map(items, & &1.id)) == ["p1", "r1"]
      assert Enum.find(items, &(&1.id == "r1")).node == "s2"
    end

    test "root timeline places them as :item cards with the session name" do
      items = Model.chat_items(@posts, @results, @atts)
      names = %{"s1" => "builder", "s2" => "tester"}
      cards = Timeline.build_cards("root", true, %{asks: [], grants: [], sessions: [], items: items}, &names[&1])
      assert Enum.map(cards, &{&1._card, &1.row.id, &1.from}) == [{:item, "p1", "builder"}, {:item, "r1", "tester"}]
    end

    test "key result renders as the full card, an old milestone with a figure as a plain claim card, other results as one line" do
      items =
        Map.new(
          Model.chat_items(@posts, @results, @atts) ++ Model.chat_items(@posts, @results, @atts, only: "s2"),
          &{&1.id, &1}
        )

      ms =
        render_component(&PoliankaWeb.ReportLive.Components.chat_item/1,
          it: Map.put(items["p1"], :full, true),
          from: "builder"
        )

      refute ms =~ "Milestone"
      assert ms =~ "builder" and ms =~ ~s(href="/n/s1/report")
      assert ms =~ "data-lightbox" and ms =~ "data-mermaid"
      key = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: items["r1"], from: "tester")

      assert key =~ "citem" and key =~ "f-card res key" and key =~ "Key result" and key =~ ~s(phx-value-id="r1") and
               key =~ "f-met"

      assert ms =~ "f-card"
      refute ms =~ " ms"
      minor = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: items["r2"], from: "tester")
      assert minor =~ "Minor finding" and minor =~ ~s(phx-click="pop")
      assert minor =~ "f-card"
    end

    test "the whole claim card is one click target; the inner card and the carousel add no dead zones" do
      items = Map.new(Model.chat_items(@posts, @results, @atts, only: "s2"), &{&1.id, &1})

      for id <- ["r1", "r2"] do
        html = render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: items[id], from: "tester")
        [art] = Regex.run(~r/<article[^>]*>/, html)
        assert art =~ ~s(phx-click="pop") and art =~ ~s(phx-value-id="#{id}") and art =~ ~s(role="button")
        refute html =~ "f-open"
        refute html =~ "data-no-pop"
        refute Regex.match?(~r/class="f-card[^"]*"[^>]*phx-click/, html)
      end
    end

    test "a session's own page gets every post and result of that session as a full card" do
      items = Model.chat_items(@posts, @results, @atts, only: "s2")
      assert Enum.sort(Enum.map(items, & &1.id)) == ["r1", "r2"]
      assert Enum.sort(Enum.map(Model.chat_items(@posts, @results, @atts, only: "s1"), & &1.id)) == ["p1", "p2"]

      cards =
        Timeline.build_cards("s2", false, %{asks: [], grants: [], sessions: [], items: items}, fn _ -> "tester" end)

      assert Enum.map(cards, &{&1._card, &1.row.id}) == [{:item, "r1"}, {:item, "r2"}]

      minor =
        render_component(&PoliankaWeb.ReportLive.Components.chat_item/1, it: Enum.at(cards, 1).row, from: "tester")

      assert minor =~ "f-card" and minor =~ "Minor finding"
    end
  end
end
