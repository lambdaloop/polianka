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


defmodule PoliankaWeb.ReportLivePopTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    @sha String.duplicate("ab", 32)
    def report(_nid) do
      blk = fn id, kind, body, pos -> %{"session" => "s1", "block_id" => id, "kind" => kind, "body" => body, "rev" => 1, "pos" => pos} end
      figs = for i <- 1..3, do: blk.("f#{i}", "figure", %{"blob" => "sha256:" <> String.duplicate("#{i}a", 32), "caption" => "fig #{i}"}, 10 + i)

      {:ok,
       %{
         report: %{"session" => "s1", "rev" => 3, "variant" => "full", "title" => "T", "updated_at" => "2026-11-21T10:20:00Z"},
         blocks: [
           blk.("c1", "claim", %{"text" => "X is faster", "label" => "inferred", "confidence" => "high"}, 1),
           blk.("t1", "table", %{"title" => "nums", "columns" => ["k", "v"], "rows" => for(i <- 1..12, do: ["r#{i}", i])}, 3)
         ] ++ figs,
         node: %{"id" => "s1", "name" => "sess", "status" => "idle"},
         posts: [
           %{"id" => "p1", "node" => "s1", "takeaway" => "a milestone", "text" => "milestone body", "level" => "milestone", "created_at" => "2026-11-21T09:00:00Z"},
           %{"id" => "p3", "node" => "s1", "takeaway" => "one liner", "text" => "hidden line text", "level" => "fyi", "created_at" => "2026-11-21T08:00:00Z"},
           %{"id" => "p2", "node" => "s1", "takeaway" => "res post", "level" => "fyi", "created_at" => "2026-11-21T09:30:00Z"},
           %{"id" => "p4", "node" => "s1", "takeaway" => "two figs", "level" => "fyi", "created_at" => "2026-11-21T07:00:00Z"},
           %{"id" => "p5", "node" => "s1", "takeaway" => "plain claim", "level" => "fyi", "created_at" => "2026-11-21T06:00:00Z"}
         ],
         results: [%{"id" => "r1", "post" => "p2", "node" => "s1", "claim" => "key claim", "key" => 1, "status" => "accepted", "created_at" => "2026-11-21T09:30:00Z",
                     "confidence" => "med", "metrics" => %{"tests_passed" => %{"value" => 27, "better" => "higher"}}},
                   %{"id" => "r2", "post" => "p5", "node" => "s1", "claim" => "plain claim", "key" => 0, "status" => "accepted", "created_at" => "2026-11-21T06:00:00Z",
                     "confidence" => "med", "metrics" => %{"tests_passed" => %{"value" => 27, "better" => "higher"}}}],
         attachments:
           [%{"post" => "p5", "idx" => 0, "kind" => "table", "meta" => %{"table" => %{"title" => "timings", "columns" => [%{"name" => "step"}, %{"name" => "s", "unit" => "s", "better" => "lower"}],
                "rows" => for(i <- 1..7, do: ["step#{i}", i * 1.5])}}},
            %{"post" => "p5", "idx" => 1, "kind" => "markdown", "blob" => "sha256:" <> String.duplicate("ee", 32), "name" => "notes.md", "bytes" => 4096},
            %{"post" => "p5", "idx" => 2, "kind" => "file", "blob" => "sha256:" <> String.duplicate("ef", 32), "name" => "run.bin"}] ++
           for(i <- 0..2, do: %{"post" => "p1", "idx" => i, "blob" => "sha256:" <> String.duplicate("c#{i}", 32), "kind" => "image", "mime" => "image/png", "caption" => "pf#{i}"}) ++
             for(i <- 0..1, do: %{"post" => "p4", "idx" => i, "blob" => "sha256:" <> String.duplicate("d#{i}", 32), "kind" => "image", "mime" => "image/png", "caption" => "q#{i}"}),
         revisions: [%{"rev" => 3}]
       }}
    end

    def sha, do: @sha
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(:polianka, PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []), secret_key_base: String.duplicate("k", 64), server: false))

      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end

    :ok
  end

  setup do
    Application.put_env(:polianka, :web_read, FakeRead)
    on_exit(fn -> Application.delete_env(:polianka, :web_read) end)
    {:ok, lv, html} = live_isolated(build_conn(), PoliankaWeb.ReportLive, session: %{"nid" => "s1"})
    {:ok, lv: lv, html: html}
  end

  defp dialog(lv), do: lv |> element("#rp-pop") |> render()

  test "cards are clickable and the popup starts closed", %{lv: lv, html: html} do
    assert html =~ ~s(phx-hook="RpPop")
    refute dialog(lv) =~ "data-open"
    assert has_element?(lv, ~s(.f-card[phx-click="pop"][phx-value-id="p1"]))
    assert has_element?(lv, ~s(.f-line[phx-click="pop"][phx-value-id="p3"]))
    assert has_element?(lv, ~s(.f-pin[phx-click="pop"][phx-value-id="r1"]))
    assert has_element?(lv, ~s(.f-tile[phx-click="pop"]))
  end

  test "clicking a card opens the full card; next/prev page through; close closes", %{lv: lv} do
    lv |> element(~s(.f-card[phx-value-id="p1"])) |> render_click()
    d = dialog(lv)
    assert d =~ ~s(data-open="p1") and d =~ "milestone body" and d =~ "pf0" and d =~ "pf2" and d =~ "/d/view1600"
    # sequence: pinned r1, then feed p1, p2?, p3 (filter all)
    assert d =~ ~r{\d / \d}
    lv |> element("#rp-pop .p-next") |> render_click()
    assert dialog(lv) =~ ~s(data-open="p3")
    lv |> element("#rp-pop .p-prev") |> render_click()
    assert dialog(lv) =~ ~s(data-open="p1")
    lv |> element("#rp-pop .p-x") |> render_click()
    refute dialog(lv) =~ "data-open"
  end

  test "keys: j/k/arrows step, Escape closes, unknown ids are ignored", %{lv: lv} do
    render_click(lv, "pop", %{"id" => "r1"})
    assert dialog(lv) =~ ~s(data-open="r1")
    assert dialog(lv) =~ "1 / "
    render_hook(lv, "popkey", %{"key" => "k"})
    assert dialog(lv) =~ ~s(data-open="r1")
    render_hook(lv, "popkey", %{"key" => "j"})
    assert dialog(lv) =~ ~s(data-open="p1")
    render_hook(lv, "popkey", %{"key" => "ArrowLeft"})
    assert dialog(lv) =~ ~s(data-open="r1")
    render_hook(lv, "popkey", %{"key" => "Escape"})
    refute dialog(lv) =~ "data-open"
    render_click(lv, "pop", %{"id" => "nope"})
    refute dialog(lv) =~ "data-open"
  end

  test "+N figures opens the viewer, sheet tile opens it too", %{lv: lv} do
    lv |> element(~s(.f-n[phx-value-id="p4"])) |> render_click()
    assert dialog(lv) =~ ~s(data-open="p4") and dialog(lv) =~ "q1"
    render_click(lv, "popclose", %{})
    lv |> element(~s(.f-tile[phx-value-id="p4"])) |> render_click()
    assert dialog(lv) =~ ~s(data-open="p4")
  end

  test "the › on a one-line post shows its text in place", %{lv: lv} do
    assert has_element?(lv, ~s(.f-it[data-id="p3"] .f-txt[hidden]))
    lv |> element(~s(.f-line .f-x[phx-value-id="p3"])) |> render_click()
    refute has_element?(lv, ~s(.f-it[data-id="p3"] .f-txt[hidden]))
    assert has_element?(lv, ~s(.f-x[phx-value-id="p3"][aria-expanded="true"]))
    refute dialog(lv) =~ "data-open"
  end

  test "evidence toggle, table more rows, all figures", %{lv: lv} do
    lv |> element(".rp-more") |> render_click()
    refute has_element?(lv, ".rp-claim.ev-open")
    lv |> element(".rp-ev") |> render_click()
    assert has_element?(lv, ".rp-claim.ev-open")
    lv |> element(".rp-ev") |> render_click()
    refute has_element?(lv, ".rp-claim.ev-open")

    # Numbers drawer tables are the shared table card: units, best-value marks, a CSS "+N more rows"
    assert has_element?(lv, ".rp-tbl .ptable")
    assert has_element?(lv, ".rp-tbl label.tmore")

    refute has_element?(lv, ".rp-figs.all")
    lv |> element(".rp-figs button.rp-link") |> render_click()
    assert has_element?(lv, ".rp-figs.all")
    assert has_element?(lv, ~s(.rp-figs a.lb[data-lightbox][data-full]))
  end

  test "result card: inline table, metrics, confidence, openable docs", %{lv: lv} do
    card = lv |> element(~s(.f-it[data-id="r2"])) |> render()
    assert card =~ "timings" and card =~ ~s(class="f-tab")
    assert card =~ "tests passed" and card =~ "27" and card =~ "↑"
    assert card =~ "confidence medium"
    assert card =~ ~s(href="/blob/#{String.duplicate("ee", 32)}/d/text?name=notes.md") and card =~ "4 KB"
    assert card =~ ~s(download="run.bin")

    render_click(lv, "pop", %{"id" => "r2"})
    d = dialog(lv)
    assert d =~ "tests passed" and d =~ "confidence medium" and d =~ "notes.md" and d =~ "timings"
  end
end
