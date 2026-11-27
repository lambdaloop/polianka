defmodule PoliankaWeb.SidebarNewTest do
  # the new sidebar: Watching box, filter pills, status dots, stars, topic pictures and sentence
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

    test "rows render the dot class and never a state word" do
      html =
        render([
          topic([
            n(%{id: "a", name: "ask", status: "needs_you"}),
            n(%{id: "b", name: "bad", status: "errored"}),
            n(%{id: "c", name: "rest", status: "idle"}),
            n(%{id: "d", name: "busy", status: "working", live: true})
          ])
        ])

      assert html =~ "sdot k-move"
      assert html =~ "sdot k-stuck"
      assert html =~ "sdot k-rest"
      # one dot per quiet/asking row: working has none (3 rows + 3 legend dots)
      assert length(Regex.scan(~r/class="sdot k-/, html)) == 6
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

      prefs = %{SidebarPrefs.empty() | starred: ["c", "d"], watched: ["b", "gone"]}
      v = Model.side_view([topic(kids)], prefs, t)
      assert %{star: 2, need: 2, old: 1, recent_n: 3} = v
      # a watched session that no longer exists is skipped
      assert [%{s: %{id: "b"}}] = v.watching
    end

    test "the pill row has the four filters with counts, no All pill, on one line" do
      html = render([topic([n(%{id: "a", status: "needs_you"})])])
      for f <- ~w(star need old recent), do: assert(html =~ ~s(data-filter="#{f}"))
      refute html =~ ~s(data-filter="all")
      assert html =~ "Needs you"
      assert html =~ "Unvisited 1d+"
      assert html =~ "Recent"
      assert File.read!("priv/static/sidebar.css") =~ ".sb-pills"
      assert File.read!("priv/static/sidebar.css") =~ "nowrap"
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

  describe "watching box" do
    test "lists watched sessions in the order added with picture, name, time and a remove button" do
      kids = [n(%{id: "a", name: "alpha"}), n(%{id: "b", name: "beta", status: "needs_you"})]
      prefs = %{SidebarPrefs.empty() | watched: ["b", "a"]}
      html = render([topic(kids)], prefs)
      [box] = Regex.run(~r/<div class="sb-watch".*?<div class="sb-pills"/s, html)
      assert box =~ "Watching · 2"
      assert :binary.match(box, "beta") < :binary.match(box, "alpha")
      assert box =~ "side_unwatch"
      assert box =~ "/static/pics/"
      refute html =~ "fine to let some go"
      refute box =~ ~r/\d+\s*%/
    end

    test "empty box says how to add, and more than seven gets the soft note" do
      assert render([topic([])]) =~ "stays in sight here"
      kids = for i <- 1..8, do: n(%{id: "w#{i}", name: "s#{i}"})
      html = render([topic(kids)], %{SidebarPrefs.empty() | watched: Enum.map(kids, & &1.id)})
      assert html =~ "Watching · 8"
      assert html =~ "fine to let some go"
    end

    test "a finished session stays in the box" do
      kids = [n(%{id: "f", name: "finished one", done: true, status: "complete"})]
      html = render([topic(kids)], %{SidebarPrefs.empty() | watched: ["f"]})
      assert html =~ "Watching · 1"
      assert html =~ "finished one"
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
      assert html =~ "where to?"
      refute html =~ ~r/sessions\s*·/i
    end

    test "the topic sentence shows when set" do
      html = render([topic([])], %{SidebarPrefs.empty() | note: %{"t1" => "ship by Friday"}})
      assert html =~ "ship by Friday"
    end

    test "legend names the three dots and says no dot means all well" do
      html = render([topic([])])
      assert html =~ "needs you"
      assert html =~ "resting"
      assert html =~ "stuck"
      assert html =~ "none = all well"
    end

    test "every row has a watch and a star button, filled when on" do
      kids = [n(%{id: "a", name: "alpha"}), n(%{id: "b", name: "beta"})]
      html = render([topic(kids)], %{SidebarPrefs.empty() | starred: ["a"], watched: ["b"]})
      assert length(Regex.scan(~r/phx-click="side_star"|side_star/, html)) >= 2
      assert length(Regex.scan(~r/side_watch/, html)) >= 2
      assert html =~ ~r/class="ri star on"|ri star on/
      assert html =~ ~r/ri eye on/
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

  describe "running jobs" do
    @badge %{n: 2, text: "⧗", tip: "2 watches running", head: "2 watches running"}

    test "only rows with running jobs get the quiet ⧗ marker, and it carries no count" do
      html = render([topic([n(%{id: "a", jb: @badge, jobs: 2}), n(%{id: "b"})])])
      assert html =~ ~s(data-jobs-pop="a")
      refute html =~ ~s(data-jobs-pop="b")
      [btn] = Regex.run(~r/<button[^>]*data-jobs-pop="a"[^>]*>.*?<\/button>/s, html)
      assert btn =~ ">⧗</button>"
      refute btn =~ ~r/>\s*\d/
    end

    test "the header button counts running sessions and opens the panel, which links each one" do
      html = render([topic([n(%{id: "a", name: "alpha", jb: @badge, jobs: 2}), n(%{id: "b", name: "beta"})])])
      assert html =~ ~s(id="side-jobs-btn")
      assert html =~ ~s(popovertarget="side-jobs-pop")
      assert html =~ ~s(class="sj-n">1<)
      assert html =~ ~s(aria-label="Running jobs in 1 session")
      assert html =~ ~s(id="side-jobs-pop" class="sj-pop" popover="auto")
      assert html =~ ">alpha</a>"
      refute html =~ "Nothing running."
    end

    test "with no jobs the header button is dimmed in place and the panel says nothing is running" do
      html = render([topic([n(%{id: "a"})])])
      assert html =~ ~s(class="btn ghost icon-btn side-jobs idle")
      assert html =~ ~s(aria-label="No jobs running")
      assert html =~ "Nothing running."
      refute html =~ ~s(class="sj-n")
    end

    test "the running list counts open sessions with jobs and leaves out done ones" do
      t = now()

      kids = [
        n(%{id: "a", jb: @badge, jobs: 2, opened: t}),
        n(%{id: "d", done: true, status: "complete", jb: @badge, jobs: 2}),
        n(%{id: "c", opened: t})
      ]

      v = Model.side_view([topic(kids)], SidebarPrefs.empty(), t)
      assert v.running_n == 1
      assert [%{s: %{id: "a"}, jb: %{n: 2}}] = v.running
    end

    test "the styles and the panel-closing script ship with the shell" do
      css = File.read!("priv/static/sidebar.css")
      assert css =~ ".sj-pop"
      assert css =~ ".side-jobs.idle"
      assert File.read!("priv/static/jobs.js") =~ "side-jobs-pop"
    end
  end
end
