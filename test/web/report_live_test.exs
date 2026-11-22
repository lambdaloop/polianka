defmodule PoliankaWeb.ReportLiveTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Phoenix.Component, only: [sigil_H: 2]
  alias PoliankaWeb.ReportLive.{Model, Components}

  @sha String.duplicate("ab", 32)

  defp raw do
    blk = fn id, kind, body, pos -> %{"session" => "s1", "block_id" => id, "kind" => kind, "body" => body, "rev" => 1, "pos" => pos} end

    %{
      report: %{"session" => "s1", "rev" => 3, "variant" => "full", "title" => "T", "subtitle" => "Sub", "result" => "It works", "updated_at" => "2026-11-21T10:20:00Z"},
      blocks: [
        blk.("now", "now", %{"doing" => "testing", "next" => "ship", "done_when" => [["a", true], ["b", false]]}, 0),
        blk.("c1", "claim", %{"text" => "X is faster", "label" => "inferred", "confidence" => "high"}, 1),
        blk.("f1", "figure", %{"blob" => "sha256:" <> @sha, "caption" => "fig cap", "attachment" => "plot.png"}, 2),
        blk.("t1", "table", %{"title" => "nums", "columns" => ["k", "v"], "rows" => [["a", 1]]}, 3),
        blk.("x1", "text", %{"md" => "**bold**"}, 4),
        blk.("l1", "list", %{"items" => ["one"]}, 5),
        blk.("k1", "commits", %{"items" => [%{"sha" => "abcdef1234", "msg" => "fix"}]}, 6),
        blk.("a1", "assumptions", %{"items" => ["assume"]}, 7),
        blk.("n1", "notdone", %{"items" => ["later"]}, 8),
        blk.("h1", "link", %{"href" => "https://x.org", "title" => "site"}, 9)
      ],
      node: %{"id" => "s1", "name" => "sess", "cost_usd" => 1.5, "status" => "idle"},
      posts: [
        %{"id" => "p1", "node" => "s1", "takeaway" => "a milestone", "text" => "body", "level" => "milestone", "created_at" => "2026-11-21T09:00:00Z"},
        %{"id" => "p2", "node" => "s1", "takeaway" => "res post", "level" => "fyi", "created_at" => "2026-11-21T09:30:00Z"}
      ],
      results: [%{"id" => "r1", "post" => "p2", "node" => "s1", "claim" => "key claim", "key" => 1, "status" => "accepted", "created_at" => "2026-11-21T09:30:00Z"}],
      attachments: [%{"post" => "p1", "idx" => 0, "blob" => "sha256:" <> String.duplicate("cd", 32), "kind" => "image", "mime" => "image/png"}],
      revisions: [%{"rev" => 3}, %{"rev" => 2}]
    }
  end

  test "model: blocks, pinned key result, feed, chips" do
    m = Model.build(raw(), "s1")
    assert m.title == "T" and m.result == "It works" and m.rev == 3
    assert [%{id: "r1", kind: "result"}] = m.pinned
    assert [%{id: "p1", imgs: [_]}] = m.feed
    assert m.now.n_done == 1 and m.now.doing == "testing"
    assert [%{mark: "inferred", confidence: "high"}] = m.claims
    assert [%{blob: @sha}] = m.extra_figures
    assert Enum.map(m.more, & &1.id) == ~w(commits assumptions notdone now findings numbers notes)
    assert m.n_revs == 2
  end

  test "no report and no activity is nil" do
    assert Model.build(%{report: nil, blocks: []}, "s1") == nil
  end

  test "card renders hero figure and markdown" do
    [it] = Model.build(raw(), "s1").feed
    assigns = %{it: it}
    html = rendered_to_string(~H"<Components.card it={@it} />")
    assert html =~ "f-hero" and html =~ "/d/view1600" and html =~ "Milestone" and html =~ "body"
  end

  test "layout caps cards and sends the rest to the sheet" do
    items = for i <- 1..10, do: %{id: "p#{i}", at: "2026-11-21T0#{rem(i, 10)}:00:00Z", kind: "post", level: "fyi", new: false, figures: []}
    {rows, tail, any} = Components.layout(items, "cards", "all", "8")
    assert tail == 2 and any == 10 and Enum.count(rows, &elem(&1, 1)) == 8
  end
end
