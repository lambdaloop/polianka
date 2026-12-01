defmodule PoliankaWeb.ReportLiveTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Phoenix.Component, only: [sigil_H: 2]
  alias PoliankaWeb.ReportLive.{Model, Components}

  @sha String.duplicate("ab", 32)

  defp raw do
    blk = fn id, kind, body, pos ->
      %{"session" => "s1", "block_id" => id, "kind" => kind, "body" => body, "rev" => 1, "pos" => pos}
    end

    %{
      report: %{
        "session" => "s1",
        "rev" => 3,
        "variant" => "full",
        "title" => "T",
        "subtitle" => "Sub",
        "result" => "It works",
        "updated_at" => "2026-11-21T10:20:00Z"
      },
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
        %{
          "id" => "p1",
          "node" => "s1",
          "takeaway" => "a milestone",
          "text" => "body",
          "level" => "milestone",
          "created_at" => "2026-11-21T09:00:00Z"
        },
        %{
          "id" => "p2",
          "node" => "s1",
          "takeaway" => "res post",
          "level" => "fyi",
          "created_at" => "2026-11-21T09:30:00Z"
        }
      ],
      results: [
        %{
          "id" => "r1",
          "post" => "p2",
          "node" => "s1",
          "claim" => "key claim",
          "key" => 1,
          "status" => "accepted",
          "created_at" => "2026-11-21T09:30:00Z"
        }
      ],
      attachments: [
        %{
          "post" => "p1",
          "idx" => 0,
          "blob" => "sha256:" <> String.duplicate("cd", 32),
          "kind" => "image",
          "mime" => "image/png"
        }
      ],
      revisions: [%{"rev" => 3}, %{"rev" => 2}]
    }
  end

  test "model: blocks, pinned key result, feed, chips" do
    m = Model.build(raw(), "s1")
    assert m.title == "T" and m.result == "It works" and m.rev == 3
    assert m.pinned == []
    # claims-only: the cited key result and the post with a figure are claims; the feed keeps no posts
    assert [
             %{id: "r1", kind: "result", key: true, cl: %{title: "key claim", state: "current", v: 1}},
             %{id: "p1", imgs: [_], cl: %{from_post: true}}
           ] = m.cl

    assert m.feed == []
    assert m.now.n_done == 1 and m.now.doing == "testing"
    assert [%{mark: "inferred", confidence: "high"}] = m.claims
    assert [%{blob: @sha}] = m.extra_figures
    # commits moved out of the "more" chips into the Development section (step 7)
    # Done when lives in Development only (spec R10)
    assert Enum.map(m.more, & &1.id) == ~w(assumptions findings numbers notes)
    assert Enum.map(m.done_when, & &1["state"]) == ~w(done open)
    assert [%{"sha" => "abcdef1234", "msg" => "fix", "led" => []}] = m.commits
    assert m.n_revs == 2
  end

  test "the reports to manager chip has reports to show in its drawer" do
    rep = %{
      "id" => "rp1",
      "node" => "s1",
      "takeaway" => "shipped the thing",
      "reason" => "done",
      "ts" => "2026-11-21T10:00:00Z"
    }

    m = Model.build(Map.put(raw(), :reported, [rep]), "s1")

    assert Enum.any?(m.more, &(&1.id == "reports"))
    assert [%{kind: "report", takeaway: "shipped the thing"}] = m.reports
    assert length(m.reports) == Enum.find(m.more, &(&1.id == "reports")).n
  end

  test "no report and no activity is nil" do
    assert Model.build(%{report: nil, blocks: []}, "s1") == nil
  end

  test "card renders the figure carousel and markdown" do
    it = Enum.find(Model.build(raw(), "s1").cl, &(&1.id == "p1"))
    assigns = %{it: it}
    html = rendered_to_string(~H"<Components.card it={@it} />")
    assert html =~ "p-car" and refute_hero(html) and html =~ "/d/thumb480" and refute_milestone(html) and html =~ "body"
  end

  test "a blob-less file on a claim keeps its post's node, so it can open from its path" do
    post = %{
      "id" => "p9",
      "node" => "s1",
      "takeaway" => "outline v1",
      "text" => "x",
      "level" => "fyi",
      "created_at" => "2026-11-21T10:00:00Z"
    }

    att = %{
      "post" => "p9",
      "idx" => 0,
      "blob" => nil,
      "local_path" => "dev/sessions/s1/studio/outline/v1.md",
      "kind" => "file",
      "meta" => %{"name" => "v1.md"}
    }

    raw = raw() |> Map.update!(:posts, &(&1 ++ [post])) |> Map.update!(:attachments, &(&1 ++ [att]))
    it = Enum.find(Model.build(raw, "s1").cl, &(&1.id == "p9"))
    assert [doc] = it.docs
    assert doc["node"] == "s1"
    assert doc["local_path"] == "dev/sessions/s1/studio/outline/v1.md"
  end

  defp refute_milestone(html), do: not (html =~ "Milestone")
  defp refute_hero(html), do: not (html =~ "f-hero")

  test "layout caps cards and sends the rest to the sheet" do
    items =
      for i <- 1..10,
          do: %{
            id: "p#{i}",
            at: "2026-11-21T0#{rem(i, 10)}:00:00Z",
            kind: "post",
            level: "fyi",
            new: false,
            figures: []
          }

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
      blk = fn id, kind, body, pos ->
        %{"session" => "s1", "block_id" => id, "kind" => kind, "body" => body, "rev" => 1, "pos" => pos}
      end

      figs =
        for i <- 1..3,
            do:
              blk.(
                "f#{i}",
                "figure",
                %{"blob" => "sha256:" <> String.duplicate("#{i}a", 32), "caption" => "fig #{i}"},
                10 + i
              )

      {:ok,
       %{
         report: %{
           "session" => "s1",
           "rev" => 3,
           "variant" => "full",
           "title" => "T",
           "updated_at" => "2026-11-21T10:20:00Z"
         },
         blocks:
           [
             blk.("c1", "claim", %{"text" => "X is faster", "label" => "inferred", "confidence" => "high"}, 1),
             blk.(
               "t1",
               "table",
               %{"title" => "nums", "columns" => ["k", "v"], "rows" => for(i <- 1..12, do: ["r#{i}", i])},
               3
             )
           ] ++ figs,
         node: %{"id" => "s1", "name" => "sess", "status" => "idle"},
         posts: [
           %{
             "id" => "p1",
             "node" => "s1",
             "takeaway" => "a milestone",
             "text" => "milestone body",
             "level" => "milestone",
             "created_at" => "2026-11-21T09:00:00Z"
           },
           %{
             "id" => "p3",
             "node" => "s1",
             "takeaway" => "one liner",
             "text" => "hidden line text",
             "level" => "fyi",
             "created_at" => "2026-11-21T08:00:00Z"
           },
           %{
             "id" => "p2",
             "node" => "s1",
             "takeaway" => "res post",
             "level" => "fyi",
             "created_at" => "2026-11-21T09:30:00Z"
           },
           %{
             "id" => "p4",
             "node" => "s1",
             "takeaway" => "two figs",
             "level" => "fyi",
             "created_at" => "2026-11-21T07:00:00Z"
           },
           %{
             "id" => "p5",
             "node" => "s1",
             "takeaway" => "plain claim",
             "level" => "fyi",
             "created_at" => "2026-11-21T06:00:00Z"
           }
         ],
         results: [
           %{
             "id" => "r1",
             "post" => "p2",
             "node" => "s1",
             "claim" => "key claim",
             "key" => 1,
             "status" => "accepted",
             "created_at" => "2026-11-21T09:30:00Z",
             "confidence" => "med",
             "metrics" => %{"tests_passed" => %{"value" => 27, "better" => "higher"}}
           },
           %{
             "id" => "r2",
             "post" => "p5",
             "node" => "s1",
             "claim" => "plain claim",
             "key" => 0,
             "status" => "accepted",
             "created_at" => "2026-11-21T06:00:00Z",
             "confidence" => "med",
             "metrics" => %{"tests_passed" => %{"value" => 27, "better" => "higher"}}
           }
         ],
         attachments:
           [
             %{
               "post" => "p5",
               "idx" => 0,
               "kind" => "table",
               "meta" => %{
                 "table" => %{
                   "title" => "timings",
                   "columns" => [%{"name" => "step"}, %{"name" => "s", "unit" => "s", "better" => "lower"}],
                   "rows" => for(i <- 1..7, do: ["step#{i}", i * 1.5])
                 }
               }
             },
             %{
               "post" => "p5",
               "idx" => 1,
               "kind" => "markdown",
               "blob" => "sha256:" <> String.duplicate("ee", 32),
               "name" => "notes.md",
               "bytes" => 4096
             },
             %{
               "post" => "p5",
               "idx" => 2,
               "kind" => "file",
               "blob" => "sha256:" <> String.duplicate("ef", 32),
               "name" => "run.bin"
             }
           ] ++
             for(
               i <- 0..2,
               do: %{
                 "post" => "p1",
                 "idx" => i,
                 "blob" => "sha256:" <> String.duplicate("c#{i}", 32),
                 "kind" => "image",
                 "mime" => "image/png",
                 "caption" => "pf#{i}"
               }
             ) ++
             for(
               i <- 0..1,
               do: %{
                 "post" => "p4",
                 "idx" => i,
                 "blob" => "sha256:" <> String.duplicate("d#{i}", 32),
                 "kind" => "image",
                 "mime" => "image/png",
                 "caption" => "q#{i}"
               }
             ),
         revisions: [%{"rev" => 3}]
       }}
    end

    def sha, do: @sha
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(
        :polianka,
        PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
          secret_key_base: String.duplicate("k", 64),
          server: false
        )
      )

      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end

    :ok
  end

  setup do
    Polianka.Config.put_test(:test_web_read, FakeRead)
    on_exit(fn -> Polianka.Config.delete_test(:test_web_read) end)
    {:ok, lv, html} = live_isolated(build_conn(), PoliankaWeb.ReportLive, session: %{"nid" => "s1"})
    {:ok, lv: lv, html: html}
  end

  defp dialog(lv), do: lv |> element("#rp-pop") |> render()

  test "cards are clickable and the popup starts closed", %{lv: lv, html: html} do
    assert html =~ ~s(phx-hook="RpPop")
    refute dialog(lv) =~ "data-open"
    # claims-only: a post with evidence is a claim row; a post without is a muted note
    assert has_element?(lv, ~s(#rp-s-claims .cl[phx-click="pop"][phx-value-id="p1"]))
    assert has_element?(lv, ~s(#rp-notes #nt-p3))
    refute has_element?(lv, ~s(.f-card))
    # no Chat tab: Research is the default and holds the claims and the posts feed
    refute has_element?(lv, "#rp-tab-chat")
    assert has_element?(lv, ~s(#rp-tab-research.on))
    assert has_element?(lv, ~s(#rp-s-claims .cl.key[phx-click="pop"][phx-value-id="r1"]))
  end

  test "clicking a card opens the full card; next/prev page through; close closes", %{lv: lv} do
    lv |> element(~s(#rp-s-claims .cl[phx-value-id="p1"])) |> render_click()
    d = dialog(lv)
    assert d =~ ~s(data-open="p1") and d =~ "milestone body" and d =~ "pf0" and d =~ "pf2" and d =~ "/d/view1600"
    # sequence: the claims only, newest first: r1, p1, p4, r2
    assert d =~ ~r{\d / \d}
    lv |> element("#rp-pop .p-next") |> render_click()
    assert dialog(lv) =~ ~s(data-open="p4")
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

  test "a claim with figures shows a thumbnail carousel and opens the viewer", %{lv: lv} do
    assert has_element?(lv, ~s(#rp-s-claims .cl[data-id="p4"] .p-car .pc-t))
    render_click(lv, "pop", %{"id" => "p4"})
    assert dialog(lv) =~ ~s(data-open="p4") and dialog(lv) =~ "q1"
  end

  test "a post without evidence is a muted note in the folded Notes list, not a claim", %{lv: lv} do
    assert has_element?(lv, ~s(details#rp-notes #nt-p3 .nt-x), "one liner")
    refute has_element?(lv, ~s(#rp-s-claims .cl[data-id="p3"]))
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
    # results are claims rows now (spec 2.1); the detail lives in the popup
    lv |> element("#rp-tab-research") |> render_click()
    row = lv |> element(~s(#rp-s-claims .cl[data-id="r2"])) |> render()
    assert row =~ "plain claim"
    refute has_element?(lv, ~s(.f-it[data-id="r2"]))

    render_click(lv, "pop", %{"id" => "r2"})
    d = dialog(lv)
    assert d =~ "tests passed" and d =~ "confidence medium" and d =~ "notes.md" and d =~ "timings"
    assert d =~ "p-tabw" and d =~ "27" and d =~ "↑"
    # a .md file is a collapsed fold that loads its text when opened
    assert d =~ ~s(<details class="mdx") and d =~ ~s(data-src="/frag/md/#{String.duplicate("ee", 32)}")
    assert d =~ ~s(download="run.bin")
  end
end

defmodule PoliankaWeb.ReportLiveSeenTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Phoenix.Component, only: [sigil_H: 2]
  alias PoliankaWeb.ReportLive.{Model, Seen, Components}

  @endpoint PoliankaWeb.Endpoint

  defmodule Read do
    def report(_nid) do
      blk = fn id, kind, body, rev ->
        %{"session" => "s1", "block_id" => id, "kind" => kind, "body" => body, "rev" => rev, "pos" => 0}
      end

      {:ok,
       %{
         report: %{
           "session" => "s1",
           "rev" => 3,
           "variant" => "full",
           "title" => "T",
           "updated_at" => "2026-11-21T10:20:00Z"
         },
         blocks: [
           blk.("c1", "claim", %{"text" => "old finding"}, 1),
           blk.("c2", "claim", %{"text" => "new finding", "result" => "rx", "confidence" => "high"}, 3),
           blk.("d1", "decision", %{"title" => "pick a db", "ask" => "a1"}, 3),
           blk.("x1", "text", %{"md" => "old note"}, 1)
         ],
         node: %{"id" => "s1", "name" => "sess", "status" => "idle"},
         topic: "t1",
         posts: [
           %{
             "id" => "p1",
             "node" => "s1",
             "takeaway" => "old post",
             "level" => "fyi",
             "created_at" => "2026-11-21T08:00:00Z"
           },
           %{
             "id" => "p2",
             "node" => "s1",
             "takeaway" => "fresh post",
             "level" => "fyi",
             "created_at" => "2026-11-21T10:00:00Z"
           }
         ],
         results: [],
         asks: [
           %{
             "id" => "a1",
             "node" => "s1",
             "takeaway" => "Which db?",
             "status" => "open",
             "question" => "Which db?",
             "options" => [%{"id" => "pg", "label" => "Postgres"}],
             "created_at" => "2026-11-21T10:00:00Z"
           }
         ],
         revisions: [
           %{
             "rev" => 2,
             "diff_line" => "+x1",
             "at" => "2026-11-21T09:00:00Z",
             "changed" => ["x1"],
             "report" => %{
               "blocks" => [
                 %{"id" => "x1", "kind" => "text", "md" => "old note"},
                 %{"id" => "gone1", "kind" => "claim", "text" => "dropped"}
               ]
             }
           },
           %{
             "rev" => 3,
             "diff_line" => "+c2 +d1 -gone1",
             "note" => "found it",
             "at" => "2026-11-21T10:20:00Z",
             "changed" => ["c2", "d1"],
             "report" => %{
               "blocks" => [
                 %{"id" => "x1", "kind" => "text", "md" => "old note"},
                 %{"id" => "c2", "kind" => "claim", "text" => "new finding"},
                 %{"id" => "d1", "kind" => "decision", "title" => "pick a db"}
               ]
             }
           }
         ]
       }}
    end
  end

  defmodule Acts do
    def send(nid, text, opts),
      do:
        (
          Kernel.send(:report_test, {:send, nid, text, opts})
          {:ok, %{}}
        )

    def answer_ask(aid, ans, opts),
      do:
        (
          Kernel.send(:report_test, {:answer, aid, ans, opts})
          {:ok, %{}}
        )

    def review_result(rid, st, opts),
      do:
        (
          Kernel.send(:report_test, {:review, rid, st, opts})
          {:ok, %{}}
        )
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(
        :polianka,
        PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
          secret_key_base: String.duplicate("k", 64),
          server: false
        )
      )

      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end

    :ok
  end

  setup do
    Process.register(self(), :report_test)
    envs = [test_web_read: Read, test_web_actions: Acts, test_report_seen: Seen.Mem, report_seen_ms: 20]
    for {k, v} <- envs, do: Application.put_env(:polianka, k, v)
    Seen.Mem.reset()

    on_exit(fn ->
      for k <- [:test_web_read, :test_web_actions, :test_report_seen, :report_seen_ms],
          do: Application.delete_env(:polianka, k)
    end)

    :ok
  end

  defp open(user \\ "lili"),
    do: live_isolated(build_conn(), PoliankaWeb.ReportLive, session: %{"nid" => "s1", "user" => user})

  test "nothing is flagged new since a last visit (removed in 97e8e9e)" do
    {:ok, raw} = Read.report("s1")
    m = Model.build(raw, "s1", %{rev: 1, at: "2026-11-21T09:30:00Z"})
    assert m.n_new == 0
    {:ok, view, html} = open()
    refute html =~ "since your last visit"
    refute html =~ "nothing new"
    send(view.pid, :seen)
    refute render(view) =~ "since your last visit"
  end

  test "header: computed state word and as-of time in ET" do
    {:ok, _lv, html} = open()
    assert html =~ "h-dot"
    assert html =~ "as of <time datetime=\"2026-11-21T10:20:00Z\">Nov 21 05:20 ET</time>"
    if p = System.get_env("DUMP_HTML"), do: File.write!(p, html)
  end

  test "rev_model: rows, changed, gone, prev/next" do
    {:ok, raw} = Read.report("s1")
    h = Model.rev_model(raw.revisions, 3)
    assert h.prev == 2 and h.next == nil and h.latest == 3 and h.note == "found it"
    assert Enum.map(h.rows, &{&1.id, &1.chg}) == [{"x1", false}, {"c2", true}, {"d1", true}]
    assert [%{id: "gone1", kind: "Finding", gist: "dropped"}] = h.gone
    assert Model.rev_model(raw.revisions, 9) == nil
  end

  test "R1: no pending ask on the report page; decisions point to Needs you", %{} do
    {:ok, lv, _html} = open()
    refute has_element?(lv, "#rp-needs")
    refute has_element?(lv, "#ask-a1")
    lv |> element(".rp-more") |> render_click()
    assert has_element?(lv, ~s(.rp-dec a[href="/inbox"]))
  end

  test "history button opens the revision scrubber and steps", %{} do
    {:ok, lv, _} = open()
    lv |> element(~s(.rp-meta button.rp-link[phx-click="hist"])) |> render_click()
    h = lv |> element("#rp-hist") |> render()
    assert h =~ "v3" and h =~ "found it" and h =~ "dropped" and h =~ "<s>"
    lv |> element(~s(#rp-hist button[phx-value-rev="2"])) |> render_click()
    assert lv |> element("#rp-hist") |> render() =~ "+x1"
    lv |> element(~s(#rp-hist button[aria-label="Close history"])) |> render_click()
    refute has_element?(lv, "#rp-hist")
  end

  test "the report has no chat column; the header links to the full chat page" do
    {:ok, lv, _} = open()
    refute has_element?(lv, ".rp-chatf")
    assert has_element?(lv, ~s(a[href="/n/s1"]))
  end

  test "claims have no Accept / Reject buttons (R5: results are accepted by default)" do
    {:ok, lv, _} = open()
    lv |> element(".rp-more") |> render_click()
    refute has_element?(lv, ~s(button[phx-click="review"]))
  end

  test "chat report card: alert tier is a primary card with thumbnail; done shows Mark complete" do
    blocked =
      PoliankaWeb.ReportCard.item(%{
        "session" => "s9",
        "name" => "w",
        "reason" => "blocked",
        "takeaway" => "Stuck on auth",
        "at" => "2026-11-21T10:00:00Z"
      })

    blocked = put_in(blocked.rep[:thumb], %{"blob" => "abc", "derivs" => %{"thumb480" => "abc/d/thumb480"}})
    assigns = %{it: blocked}
    html = rendered_to_string(~H'<Components.chat_item it={@it} from="w" />')

    assert html =~ "r-alert" and html =~ "⚠" and html =~ "Stuck on auth" and html =~ "/blob/abc/d/thumb480" and
             html =~ "rx-menu" and html =~ "Open full report"

    done =
      PoliankaWeb.ReportCard.item(%{
        "session" => "s9",
        "name" => "w",
        "reason" => "done",
        "takeaway" => "Shipped",
        "at" => "2026-11-21T10:00:00Z"
      })

    assigns = %{it: done}
    html = rendered_to_string(~H"<Components.chat_item it={@it} />")
    assert html =~ ~s(phx-click="complete") and html =~ ~s(phx-value-node="s9") and not (html =~ "r-alert")
    assigns = %{it: put_in(done.rep[:status], "complete")}
    refute rendered_to_string(~H"<Components.chat_item it={@it} />") =~ ~s(phx-click="complete")
  end

  test "a burst of topic events schedules one refresh and never reads synchronously" do
    s0 = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "s1", report: %{topic: "t1"}}}
    {:noreply, s1} = PoliankaWeb.ReportLive.handle_info({:events, [1]}, s0)
    {:noreply, s2} = PoliankaWeb.ReportLive.handle_info({:events, [2]}, s1)
    {:noreply, s3} = PoliankaWeb.ReportLive.handle_info({:events, [3]}, s2)
    assert s3.assigns.refresh_pending and s3.assigns.report == s0.assigns.report
    assert_receive :refresh, 2000
    refute_receive :refresh, 700
  end
end
