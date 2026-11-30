defmodule PoliankaWeb.SidebarNewTest do
  # the new sidebar: topic picture strip, filter pills, status dots, stars, topic pictures and sentence
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.{Sidebar, SidebarPrefs}
  alias PoliankaWeb.Sidebar.Model

  @day 86_400_000_000

  defp now, do: System.os_time(:microsecond)
  defp iso(us), do: us |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()

  defp n(over) do
    m = Map.merge(%{id: "x#{System.unique_integer([:positive])}"}, over)

    Map.merge(
      %{
        key: "s:" <> m.id,
        topic: "t1",
        id: m.id,
        name: "sess",
        status: "idle",
        live: false,
        done: false,
        unread: nil,
        kids: [],
        rep_new: 0,
        opened: 0,
        created: iso(now()),
        at: iso(now()),
        jobs: 0,
        href: "/n/x"
      },
      over
    )
  end

  defp topic(kids, over \\ %{}) do
    done = Enum.count(kids, & &1.done)

    Map.merge(
      %{
        key: "t:t1",
        id: "t1",
        name: "Topic one",
        kids: kids,
        need: 0,
        fail: 0,
        n: length(kids),
        n_done: done,
        n_unseen: 0,
        href: "/t/t1",
        alt: nil,
        status: "idle",
        manager: nil,
        unread: nil,
        done_open: false
      },
      over
    )
  end

  defp render(side, prefs \\ SidebarPrefs.empty()) do
    side = Enum.map(side, &Map.put(&1, :prefs, prefs))
    render_component(&Sidebar.side/1, side: side, cur_topic: nil)
  end

  defp toggles(html), do: length(Regex.scan(~r/data-done-toggle=/, html))

  describe "status dot" do
    test "needs you is a filled orange dot, stuck a red ring, resting a hollow ring, working nothing" do
      assert Model.dot_kind(n(%{status: "needs_you"})) == :move
      assert Model.dot_kind(n(%{status: "errored"})) == :stuck
      assert Model.dot_kind(n(%{status: "idle"})) == :rest
      assert Model.dot_kind(n(%{status: "stopped"})) == :rest
      assert Model.dot_kind(n(%{status: "working", live: true})) == nil
      assert Model.dot_kind(n(%{status: "starting", live: true})) == nil
    end

    test "unknown, offline or finished sessions get no dot at all (a dot is never wrong)" do
      assert Model.dot_kind(n(%{status: "paused"})) == nil
      assert Model.dot_kind(n(%{status: "something new"})) == nil
      assert Model.dot_kind(n(%{status: "needs_you", done: true})) == nil
      assert Model.dot_kind(n(%{status: "complete", done: true})) == nil
    end

    test "a stuck session counts under Needs you, a resting one does not" do
      assert Model.need_you?(n(%{status: "errored"}))
      assert Model.need_you?(n(%{status: "needs_you"}))
      refute Model.need_you?(n(%{status: "idle"}))
      refute Model.need_you?(n(%{status: "working", live: true}))
    end

    test "rows render a left status dot, a right mark only when one is due, and never a state word" do
      html =
        render([
          topic([
            n(%{id: "a", name: "ask", status: "needs_you"}),
            n(%{id: "b", name: "bad", status: "errored"}),
            n(%{id: "c", name: "rest", status: "idle"}),
            n(%{id: "d", name: "busy", status: "working", live: true})
          ])
        ])

      # left dot: one per row, coloured by status
      assert html =~ ~s(class="ldot lk-ask")
      assert html =~ ~s(class="ldot lk-errored")
      assert html =~ ~s(class="ldot lk-idle blank")
      assert html =~ ~s(class="ldot lk-working")
      assert length(Regex.scan(~r/class="ldot lk-/, html)) == 4
      # right mark: only the ask row has one
      assert html =~ ~s(class="rk ask")
      assert length(Regex.scan(~r/class="rk /, html)) == 1
      refute html =~ ~r/>\s*(working|errored|idle)\s*</
    end
  end

  describe "filters" do
    test "unvisited means open, not opened for a day, and a session younger than a day is not" do
      t = now()
      assert Model.unvisited?(n(%{opened: t - 2 * @day, created: iso(t - 5 * @day)}), t)
      refute Model.unvisited?(n(%{opened: t - 1000, created: iso(t - 5 * @day)}), t)
      refute Model.unvisited?(n(%{opened: 0, created: iso(t - 1000)}), t)
      assert Model.unvisited?(n(%{opened: 0, created: iso(t - 3 * @day)}), t)
      refute Model.unvisited?(n(%{opened: t - 9 * @day, created: iso(t - 9 * @day), done: true}), t)
    end

    test "recent is the last five opened open sessions, newest first, finished ones left out" do
      t = now()

      kids =
        for i <- 1..7, do: n(%{id: "r#{i}", opened: t - i * 1000})

      kids = kids ++ [n(%{id: "fin", opened: t, done: true}), n(%{id: "never", opened: 0})]
      assert Model.recent_ids([topic(kids)]) == ["r1", "r2", "r3", "r4", "r5"]
    end

    test "counts for the pills come from the model and the stars" do
      t = now()

      kids = [
        n(%{id: "a", status: "needs_you", opened: t - 10}),
        n(%{id: "b", status: "errored", opened: t - 20}),
        n(%{id: "c", opened: t - 3 * @day, created: iso(t - 4 * @day)}),
        n(%{id: "d", done: true, status: "complete"})
      ]

      prefs = %{SidebarPrefs.empty() | starred: ["c", "d"]}
      v = Model.side_view([topic(kids)], prefs, t)
      assert %{star: 2, need: 2, old: 1, recent_n: 3} = v
      refute Map.has_key?(v, :watching)
    end

    test "the pill row has the five filters with counts, no All pill, and wraps onto rows" do
      html = render([topic([n(%{id: "a", status: "needs_you"})])])
      for f <- ~w(star need jobs old recent), do: assert(html =~ ~s(data-filter="#{f}"))
      refute html =~ ~s(data-filter="all")
      assert html =~ "Needs you"
      assert html =~ "Unvisited 1d+"
      assert html =~ "Recent"
      assert File.read!("priv/static/sidebar.css") =~ ".sb-pills"
      css = File.read!("priv/static/sidebar.css")
      assert css =~ ".sb-pills{display:flex;flex-wrap:wrap"
      refute css =~ ".sb-pills{display:flex;flex-wrap:nowrap"
    end

    test "each filter has its own quiet empty line" do
      html = render([topic([n(%{id: "a"})])])
      assert html =~ "Nothing waiting. Enjoy the quiet."
      assert html =~ "All visited today."
      assert html =~ "Star a session to find it here."
      assert html =~ "Nothing opened yet."
    end

    test "rows carry the filter tokens the client filter reads" do
      t = now()

      html =
        render(
          [topic([n(%{id: "a", name: "ask", status: "needs_you", opened: t, created: iso(t - 3 * @day)})])],
          %{SidebarPrefs.empty() | starred: ["a"]}
        )

      [row] = Regex.run(~r/<div class="sb-node sb-sess[^>]*>/, html)
      for tok <- ~w(need star recent), do: assert(row =~ tok)
      assert row =~ "is-star"
    end
  end

  describe "topic picture strip" do
    test "one button per topic under the search box, in list order, with a pip when a session needs you" do
      t2 =
        topic([n(%{id: "b", status: "needs_you"})], %{
          key: "t:t2",
          id: "t2",
          name: "Topic two",
          need: 1,
          status: "needs_you"
        })

      html = render([topic([n(%{id: "a"})]), t2])
      [strip] = Regex.run(~r/<div class="sb-strip".*?<div class="sb-pills"/s, html)
      assert :binary.match(strip, ~s(data-jt="t:t1")) < :binary.match(strip, ~s(data-jt="t:t2"))
      assert length(Regex.scan(~r/class="pip"/, strip)) == 1
      assert strip =~ "Topic two · 2 need you"
      assert strip =~ ~s(data-tip="Topic two · 2 need you")
      refute strip =~ ~s( title=)
      assert html =~ ~s(id="side-strip")
      assert :binary.match(html, "side-search") < :binary.match(html, "side-strip")
    end

    test "the topic you are in is outlined and Alt+Up / Alt+Down step through topics" do
      html = render_component(&Sidebar.side/1, side: [topic([])], cur_topic: "t1")
      assert html =~ ~r/class="sj on"/
      assert html =~ ~r/<a href="\/t\/[^"]+" class="sj/
      js = PoliankaWeb.Layouts.shell_js()
      assert js =~ "stepTopic" and js =~ "ArrowDown" and js =~ "jumpTopic"
    end

    test "the Watching box and the violet eye are gone" do
      html = render([topic([n(%{id: "a", name: "alpha"})])])
      refute html =~ "side-watch"
      refute html =~ "side_watch"
      refute html =~ "ri eye"
      refute html =~ "Watching"
      refute File.read!("priv/static/sidebar.css") =~ "sb-watch"
    end
  end

  describe "rows and headings" do
    test "topic heading shows picture, name, needs-you badge and open count, no sessions line" do
      kids = [
        n(%{id: "a", status: "needs_you"}),
        n(%{id: "b", status: "errored"}),
        n(%{id: "c"}),
        n(%{id: "d", done: true, status: "complete"})
      ]

      html = render([topic(kids, %{need: 1, fail: 1})])
      assert html =~ ~r/class="tbadge"[^>]*>\s*2\s*</
      assert html =~ ~r/class="tcount"[^>]*>\s*3\s*</
      assert html =~ "data-tpic=\"t1\""
      # no topic note: no note line; the topic's ⋯ menu is still there, with no hover text
      refute html =~ "sb-tnote"
      refute html =~ "data-tnote"
      assert html =~ ~s(aria-label="Topic menu for Topic one")
      refute html =~ "where to?"
      refute html =~ ~r/sessions\s*·/i
    end

    test "the topic sentence shows as plain text under the name when set" do
      html = render([topic([])], %{SidebarPrefs.empty() | note: %{"t1" => "ship by Friday"}})
      assert html =~ ~s(<div class="sb-tnote">ship by Friday</div>)
      refute html =~ "data-tnote"
    end

    test "no legend and no hover text on the sidebar's own controls" do
      html = render([topic([n(%{id: "a", name: "alpha", status: "needs_you"})])])
      refute html =~ "none = all well"
      refute html =~ "sb-legend"
      refute html =~ "One sentence about where this topic is going"
      refute html =~ ~s(data-jobs-pop)
    end

    test "the header has no collapse or expand all buttons" do
      html = render([topic([n(%{id: "a", name: "alpha"})])])
      refute html =~ ~s(id="tree-collapse")
      refute html =~ ~s(id="tree-expand")
      assert html =~ ~s(id="side-jobs-btn")
    end

    test "every row has a star button, filled when on" do
      kids = [n(%{id: "a", name: "alpha"}), n(%{id: "b", name: "beta"})]
      html = render([topic(kids)], %{SidebarPrefs.empty() | starred: ["a"]})
      assert length(Regex.scan(~r/phx-click="side_star"|side_star/, html)) >= 2
      assert html =~ ~r/class="ri star on"|ri star on/
    end

    test "a starred finished session stays in place, the others fold" do
      kids = [
        n(%{id: "a", name: "open one"}),
        n(%{id: "s", name: "starred done", done: true, status: "complete"}),
        n(%{id: "f", name: "plain done", done: true, status: "complete"})
      ]

      html = render([topic(kids)], %{SidebarPrefs.empty() | starred: ["s"]})
      assert html =~ "starred done"
      refute html =~ "plain done"
      assert html =~ "show completed (2)"
    end

    test "the completed list has a hide control above it and one below it when open" do
      kids = [
        n(%{id: "a", name: "open one"}),
        n(%{id: "f", name: "plain done", done: true, status: "complete"})
      ]

      html = render([topic(kids, %{done_open: true})])
      assert toggles(html) == 2
      assert length(Regex.scan(~r/hide completed \(1\)/, html)) == 2
      refute html =~ "show completed"
      {top, _} = :binary.match(html, "data-done-toggle")
      {open_at, _} = :binary.match(html, "open one")
      {done_at, _} = :binary.match(html, "plain done")
      assert open_at < top and top < done_at
    end

    test "folded with nothing shown, only the control below the list renders" do
      kids = [
        n(%{id: "a", name: "open one"}),
        n(%{id: "f", name: "plain done", done: true, status: "complete"})
      ]

      html = render([topic(kids)])
      assert toggles(html) == 1
      assert html =~ "show completed (1)"
      refute html =~ "hide completed"
    end

    test "folded with a starred completed session shown, the one control sits below it" do
      kids = [
        n(%{id: "s", name: "starred done", done: true, status: "complete"}),
        n(%{id: "f", name: "plain done", done: true, status: "complete"})
      ]

      html = render([topic(kids)], %{SidebarPrefs.empty() | starred: ["s"]})
      assert toggles(html) == 1
      assert html =~ "show completed (2)"
      refute html =~ "hide completed"
      {toggle, _} = :binary.match(html, "data-done-toggle")
      {starred_at, _} = :binary.match(html, "starred done")
      assert starred_at < toggle
    end

    test "more than six completed sessions group by day when the fold is open" do
      kids =
        for i <- 1..7,
            do:
              n(%{
                id: "d#{i}",
                name: "done#{i}",
                done: true,
                status: "complete",
                at: "2026-11-26T10:00:00Z",
                created: "2026-11-26T09:00:00Z"
              })

      html = render([topic(kids, %{done_open: true})])
      assert html =~ "Nov 26"
      assert html =~ "sb-day"
    end

    test "open sessions keep the order they came in (newest first) whatever their status" do
      kids = [
        n(%{id: "a", name: "aaa", status: "idle"}),
        n(%{id: "b", name: "bbb", status: "needs_you"}),
        n(%{id: "c", name: "ccc", status: "working", live: true})
      ]

      html = render([topic(kids)])
      pos = for nm <- ~w(aaa bbb ccc), do: elem(:binary.match(html, ">" <> nm <> "<"), 0)
      assert pos == Enum.sort(pos)
    end
  end

  test "sidebar.css ships with the shell and the CSS is linked" do
    assert File.exists?("priv/static/sidebar.css")
    assert File.read!("lib/polianka_web/pwa_controller.ex") =~ "sidebar.css"
    assert File.read!("lib/polianka_web/components/layouts.ex") =~ "sidebar.css"
  end

  describe "left dot and Jobs filter" do
    @badge %{n: 2, text: "2", tip: "2 watches running", head: "2 watches running"}

    test "the left dot is hollow while a session has running jobs, and filled otherwise" do
      html =
        render([
          topic([
            n(%{id: "a", name: "alpha", status: "working", live: true, jb: @badge, jobs: 2}),
            n(%{id: "b", name: "beta", status: "idle"})
          ])
        ])

      assert html =~ ~s(class="ldot lk-working hollow")
      assert html =~ ~s(class="ldot lk-idle blank")
      refute html =~ ~s(class="ldot lk-idle hollow")
    end

    test "an idle session with running jobs keeps a hollow grey dot" do
      html = render([topic([n(%{id: "c", name: "gamma", status: "idle", jb: @badge, jobs: 2})])])
      assert html =~ ~s(class="ldot lk-idle hollow")
      refute html =~ ~s(class="ldot lk-idle blank")
    end

    test "rows carry the left dot: filled for working, hollow while jobs run" do
      kids = [
        n(%{id: "a", name: "alpha", status: "working", live: true, jb: @badge, jobs: 2}),
        n(%{id: "b", name: "beta", status: "idle"})
      ]

      html = render([topic(kids)])
      assert html =~ ~s(class="ldot lk-working hollow")
      assert html =~ ~s(class="ldot lk-idle blank")
    end

    test "a row with running jobs shows the ⧗ marker in the session list; idle rows and done rows show none" do
      kids = [
        n(%{id: "a", name: "alpha", status: "working", live: true, jb: @badge, jobs: 2}),
        n(%{id: "b", name: "beta", status: "idle"}),
        n(%{id: "d", name: "delta", done: true, status: "complete", jb: @badge, jobs: 2})
      ]

      html = render([topic(kids)])
      assert length(String.split(html, ~s(data-jobs-pop="a"))) - 1 == 1
      refute html =~ ~s(data-jobs-pop="b")
      refute html =~ ~s(data-jobs-pop="d")
    end

    test "the header button opens the running-jobs panel" do
      html = render([topic([n(%{id: "a", name: "alpha", jb: @badge, jobs: 2})])])
      assert html =~ ~s(id="side-jobs-btn")
      assert html =~ ~s(popovertarget="side-jobs-pop")
      assert html =~ "Running jobs in 1 session"
      assert html =~ ~s(class="sj-name")
    end

    test "the Jobs filter counts open sessions with running jobs and leaves out done ones" do
      t = now()

      kids = [
        n(%{id: "a", jb: @badge, jobs: 2, opened: t}),
        n(%{id: "d", done: true, status: "complete", jb: @badge, jobs: 2}),
        n(%{id: "c", opened: t})
      ]

      v = Model.side_view([topic(kids)], SidebarPrefs.empty(), t)
      assert v.jobs == 1
      assert [%{jb: %{n: 2}}] = v.running
      assert render([topic(kids)]) =~ "Jobs <b>1</b>"
    end

    test "the Jobs filter has its own empty line, and the styles ship with the shell" do
      html = render([topic([n(%{id: "a"})])])
      assert html =~ ~s(class="sb-fempty" data-f="jobs">Nothing running.</p>)
      css = File.read!("priv/static/sidebar.css")
      assert css =~ ".ldot.hollow"
      assert css =~ ".ldot.blank"
      assert css =~ ".sb-strip"
      assert css =~ ".sj-tip"
      assert File.read!("lib/polianka_web/components/layouts.ex") =~ "addEventListener('focusin',stipAt)"
      assert css =~ "f-jobs"
      assert css =~ ".sj-pop"
      assert File.read!("priv/static/jobs.js") =~ "side-jobs-pop"
    end
  end
end
