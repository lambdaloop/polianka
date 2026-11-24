defmodule PoliankaWeb.UnreadTest do
  # the per-session "new report / turn ended, not looked at yet" mark and its sidebar words
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Sidebar, Unread}

  @base "2026-01-01T00:00:00Z"

  setup do
    Application.put_env(:polianka, :unread_baseline, Unread.us(@base))
    Unread.viewed("warm")
    :ets.delete(:polianka_unread, :baseline)
    nid = "n_unread_#{System.unique_integer([:positive])}"
    on_exit(fn -> Application.delete_env(:polianka, :unread_baseline) end)
    {:ok, nid: nid}
  end

  defp iso(offset_s), do: DateTime.utc_now() |> DateTime.add(offset_s) |> DateTime.to_iso8601()

  test "anything before the baseline counts as seen", %{nid: nid} do
    assert %{kind: nil, n: 0} = Unread.state(nid, "2025-12-31T00:00:00Z", false, [{:item, "2025-12-30T00:00:00Z"}])
  end

  test "new claims and notes count one each and make the report unread", %{nid: nid} do
    st = Unread.state(nid, nil, false, [{:item, "2026-02-01T00:00:00Z"}, {:item, "2026-02-02T00:00:00Z"}, {:rev, "2026-02-02T00:00:00Z"}])
    assert %{kind: :report, n: 2} = st
  end

  test "a changed report with no new item still counts as one change", %{nid: nid} do
    assert %{kind: :report, n: 1} = Unread.state(nid, nil, false, [{:rev, "2026-02-02T00:00:00Z"}, {:rev, "2026-02-03T00:00:00Z"}])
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

  test "filter tokens: own state plus the sub-sessions'" do
    assert Sidebar.filter_tokens(n(%{})) == nil
    assert Sidebar.filter_tokens(n(%{unread: :ended})) == "unseen active"
    assert Sidebar.filter_tokens(n(%{status: "needs_you"})) == "ask active"
    assert Sidebar.filter_tokens(n(%{status: "working", live: true})) == "work active"

    parent = n(%{kids: [n(%{unread: :report}), n(%{status: "working", live: true})]})
    toks = String.split(Sidebar.filter_tokens(parent))
    assert "unseen" in toks and "work" in toks and "active" in toks
  end
end
