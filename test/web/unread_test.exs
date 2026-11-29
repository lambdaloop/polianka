defmodule PoliankaWeb.UnreadTest do
  # the per-session "new report / turn ended, not looked at yet" mark and its sidebar words
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.{Sidebar, Unread}

  @base "2026-01-01T00:00:00Z"

  setup do
    Polianka.Config.put_test(:test_unread_baseline, Unread.us(@base))
    Unread.viewed("warm")
    :ets.delete(:polianka_unread, :baseline)
    nid = "n_unread_#{System.unique_integer([:positive])}"
    on_exit(fn -> Polianka.Config.delete_test(:test_unread_baseline) end)
    {:ok, nid: nid}
  end

  defp iso(offset_s), do: DateTime.utc_now() |> DateTime.add(offset_s) |> DateTime.to_iso8601()

  test "the table is owned by a supervised child of Polianka.Aux, not a stray process" do
    Unread.viewed("owner-check")
    owner = :ets.info(:polianka_unread, :owner)
    pids = for {_, pid, _, _} <- Supervisor.which_children(Polianka.Aux), is_pid(pid), do: pid
    assert owner in pids
  end

  test "anything before the baseline counts as seen", %{nid: nid} do
    assert %{kind: nil, n: 0} = Unread.state(nid, "2025-12-31T00:00:00Z", false, [{:item, "2025-12-30T00:00:00Z"}])
  end

  test "new claims and notes count one each and make the report unread", %{nid: nid} do
    st =
      Unread.state(nid, nil, false, [
        {:item, "2026-02-01T00:00:00Z"},
        {:item, "2026-02-02T00:00:00Z"},
        {:rev, "2026-02-02T00:00:00Z"}
      ])

    assert %{kind: :report, n: 2} = st
  end

  test "a changed report with no new item still counts as one change", %{nid: nid} do
    assert %{kind: :report, n: 1} =
             Unread.state(nid, nil, false, [{:rev, "2026-02-02T00:00:00Z"}, {:rev, "2026-02-03T00:00:00Z"}])
  end

  test "a turn that ended since the last visit is unseen, unless a new turn is running", %{nid: nid} do
    assert %{kind: :ended} = Unread.state(nid, "2026-02-02T00:00:00Z", false, [])
    assert %{kind: nil} = Unread.state(nid, "2026-02-02T00:00:00Z", true, [])
  end

  test "report beats turn ended", %{nid: nid} do
    assert %{kind: :report} = Unread.state(nid, "2026-02-02T00:00:00Z", false, [{:item, "2026-02-02T00:00:00Z"}])
  end

  test "opening the session or report clears it, and a later change lights it again", %{nid: nid} do
    stamps = [{:item, iso(-5)}]
    assert %{kind: :report} = Unread.state(nid, iso(-5), false, stamps)
    Unread.mark(nid, broadcast: false)
    assert %{kind: nil} = Unread.state(nid, iso(-5), false, stamps)
    assert %{kind: :ended} = Unread.state(nid, iso(5), false, [])
    assert %{kind: :report, n: 1} = Unread.state(nid, nil, false, [{:item, iso(5)}])
  end

  test "marking one node leaves the others unread" do
    a = "n_unread_a_#{System.unique_integer([:positive])}"
    b = "n_unread_b_#{System.unique_integer([:positive])}"
    Unread.mark(a, broadcast: false)
    assert %{kind: nil} = Unread.state(a, "2026-01-01T00:00:01Z", false, [])
    assert %{kind: :ended} = Unread.state(b, "2026-01-01T00:00:01Z", false, [])
  end

  defp n(over), do: Map.merge(%{status: "idle", live: false, done: false, unread: nil, kids: [], rep_new: 0}, over)

  test "state word: ask > report > ended > failed > working > done > idle" do
    assert {"ask", "ask"} = Sidebar.state_word(n(%{status: "needs_you", unread: :report}))
    assert {"report", "report"} = Sidebar.state_word(n(%{unread: :report, live: true}))
    assert {"ended", "ended"} = Sidebar.state_word(n(%{unread: :ended}))
    assert {"failed", "failed"} = Sidebar.state_word(n(%{status: "errored"}))
    assert {"working", "working"} = Sidebar.state_word(n(%{status: "working", live: true}))
    assert {"done", "done"} = Sidebar.state_word(n(%{done: true}))
    assert {"idle", "idle"} = Sidebar.state_word(n(%{}))
    # a node from a cached sidebar copy that predates the mark has no :unread
    assert {"idle", "idle"} = Sidebar.state_word(Map.delete(n(%{}), :unread))
  end

  test "active box rows: ask first, then unseen, then working; idle and done stay out" do
    side = [
      %{
        name: "T1",
        kids: [
          n(%{id: "a", name: "idle"}),
          n(%{id: "b", name: "work", status: "working", live: true}),
          n(%{id: "c", name: "ended", unread: :ended, turn_at: nil}),
          n(%{id: "d", name: "done", done: true})
        ]
      },
      %{
        name: "T2",
        kids: [
          n(%{id: "e", name: "ask", status: "needs_you"}),
          n(%{id: "f", name: "rep", unread: :report, rep_rev: 4, rep_new: 2})
        ]
      }
    ]

    rows = Sidebar.active_rows(side)

    assert Enum.map(rows, & &1.s.name) == ["ask", "ended", "rep", "work"] or
             Enum.map(rows, & &1.s.name) == ["ask", "rep", "ended", "work"]

    assert Sidebar.active_counts(rows) == {1, 2, 1}
    assert Enum.find(rows, &(&1.s.name == "ask")).topic == "T2"
  end

  test "a complete session stays out of the Active box even with a report, an ended turn, an ask or jobs" do
    side = [
      %{
        name: "T",
        kids: [
          n(%{id: "r", name: "rep", done: true, status: "complete", unread: :report}),
          n(%{id: "e", name: "end", done: true, status: "complete", unread: :ended}),
          n(%{id: "a", name: "ask", done: true, status: "needs_you"}),
          n(%{id: "w", name: "work", done: true, status: "complete", live: true}),
          n(%{id: "o", name: "open", unread: :report})
        ]
      }
    ]

    assert Enum.map(Sidebar.active_rows(side), & &1.s.name) == ["open"]
    assert Sidebar.active_counts(Sidebar.active_rows(side)) == {0, 1, 0}
    assert {"done", "done"} = Sidebar.state_word(n(%{done: true, status: "complete", unread: :report}))
  end

  test "active box sub-lines" do
    assert Sidebar.sub_line(%{s: n(%{}), cls: "ask"}) == "waiting on you"
    assert Sidebar.sub_line(%{s: n(%{rep_rev: 4, rep_new: 2}), cls: "report"}) == "report v4 · 2 new"
    assert Sidebar.sub_line(%{s: n(%{rep_new: 0}), cls: "report"}) == "report · 1 new"
    assert Sidebar.sub_line(%{s: n(%{now: "ipython · 1m"}), cls: "working"}) == "ipython · 1m"
  end

  test "row mark: shapes only (amber dot, ringed blue dot, blue dot), no text" do
    html = fn s -> Phoenix.LiveViewTest.rendered_to_string(Sidebar.mark(%{n: s, __changed__: nil})) end
    assert html.(n(%{status: "needs_you"})) =~ ~s(rk ask)
    assert html.(n(%{unread: :report, rep_rev: 4, rep_new: 2})) =~ ~s(rk rep)
    assert html.(n(%{unread: :ended})) =~ ~s(rk ud)
    refute html.(n(%{})) =~ "rk"

    for s <- [n(%{status: "needs_you"}), n(%{unread: :report, rep_new: 2}), n(%{unread: :ended})] do
      assert html.(s) |> String.replace(~r/<[^>]*>/, "") |> String.trim() == ""
    end
  end

  test "the whole sidebar row is the click target: a click on the row's empty space opens its link" do
    js = PoliankaWeb.Layouts.shell_js()
    assert js =~ "x.closest('#side .sb-row')"
    assert js =~ "el.querySelector('a.lbl')"
    # buttons and links inside the row keep their own click
    assert js =~ "!x.closest('a,button,input,select,textarea,summary,label,[role=button]')"
    assert File.read!("priv/static/core.css") =~ "#side .sb-row{cursor:pointer}"
  end

  test "a report mark and a turn-ended mark are two levels: the ended dot is the fainter one" do
    css = File.read!("priv/static/core.css")
    assert css =~ ".rk.rep{background:var(--blue-fg)}"
    assert css =~ ".rk.ud{"
    assert css =~ "opacity:.4"
  end

  test "a topic row renders no circled count: no unseen or needs-you number badge" do
    topic = %{
      key: "t1",
      id: "t1",
      name: "Topic",
      kids: [],
      need: 2,
      n: 0,
      n_unseen: 2,
      n_done: 0,
      href: "/t/t1",
      alt: nil,
      status: "needs_you",
      manager: nil,
      unread: :report
    }

    html = render_component(&Sidebar.side/1, side: [topic], cur_topic: nil)
    assert html =~ ~s(class="name">Topic)
    refute html =~ ~r/class="(badge|tb)\b/
    refute html =~ ~r/class="tb ub/
    css = File.read!("priv/static/core.css")
    refute css =~ ~r/\.badge\s*\{/
    refute css =~ ~r/\.tb\.ub/
  end

  test "no Watching box and no Active box in the sidebar" do
    html = render_component(&Sidebar.side/1, side: [], cur_topic: nil)
    refute html =~ "side-watch"
    refute html =~ "side-active"
    assert html =~ ~s(id="side-strip")
  end
end
