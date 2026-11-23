defmodule PoliankaWeb.AuditUITest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    def topics, do: {:ok, [%{id: "t1", title: "Alpha", archived: false}]}
    def topic(tid), do: {:ok, %{topic: %{"id" => tid}, manager: "n1", sessions: []}}

    def table("t1", "inbox_items"),
      do: {:ok, [%{"id" => "i1", "state" => "open", "source_type" => "turn_error", "node" => "n2", "takeaway" => "rate limit", "priority" => "now"},
                 %{"id" => "i2", "state" => "open", "source_type" => "ask", "node" => "n2", "takeaway" => "which gpu?", "priority" => "soon"},
                 %{"id" => "i3", "state" => "closed", "source_type" => "result", "takeaway" => "gone"}]}

    def results(_),
      do: {:ok, [%{id: "r1", status: "proposed", claim: "speedup 2x"}, %{id: "r2", status: "accepted", claim: "ok one"}]}

    def ledger(_),
      do: {:ok, [%{id: "e1", status: "proposed", type: "fact", text: "uses sqlite"},
                 %{id: "e2", status: "active", type: "policy", text: "no force push"}]}

    def watches(_), do: {:ok, [%{id: "w1", name: "train-job", state: "armed"}]}
  end

  defmodule FakeActions do
    defp tell(m), do: send(Application.get_env(:polianka, :pages_test_pid), m)
    def accept_result(rid, o), do: (tell({:accept, rid, o[:topic]}); {:ok, "c"})
    def request_review(rid, _), do: (tell({:rreview, rid}); {:ok, "c"})
    def review_result(rid, st, _), do: (tell({:review, rid, st}); {:ok, "c"})
    def add_ledger(tid, text, o), do: (tell({:add, tid, text, o[:type], o[:body]}); {:ok, "c"})
    def supersede_ledger(eid, text, _), do: (tell({:supersede, eid, text}); {:ok, "c"})
    def ledger_status(eid, op, _), do: (tell({:lstatus, eid, op}); {:ok, "c"})
    def remove_watch(wid, _), do: (tell({:remove, wid}); {:ok, "c"})
    def edit_watch(wid, patch, _), do: (tell({:edit, wid, patch}); {:error, :offline})
    def continue_inbox(iid, o), do: (tell({:continue, iid, o[:topic]}); {:ok, "c"})
    def dismiss_inbox(iid, _), do: (tell({:dismiss, iid}); {:ok, "c"})
    def snooze_inbox(iid, o), do: (tell({:snooze, iid, o[:hours]}); {:ok, "c"})
  end

  setup_all do
    PoliankaWeb.PagesTestEndpoint.ensure()
  end

  setup do
    Application.put_env(:polianka, :web_read, FakeRead)
    Application.put_env(:polianka, :web_actions, FakeActions)
    Application.put_env(:polianka, :pages_test_pid, self())
    path = Path.join(System.tmp_dir!(), "inbox_human_#{System.unique_integer([:positive])}.json")
    Application.put_env(:polianka, :inbox_human_path, path)

    on_exit(fn ->
      File.rm(path)
      for k <- [:web_read, :web_actions, :inbox_human_path], do: Application.delete_env(:polianka, k)
    end)

    {:ok, conn: build_conn()}
  end

  test "results: accept, request review, undo review", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.ResultsLive, session: %{"tid" => "t1", "tab" => "all"})
    view |> element("#accept-r1") |> render_click()
    assert_received {:accept, "r1", "t1"}
    refute has_element?(view, "#accept-r2")
    view |> element("#rreview-r1") |> render_click()
    assert_received {:rreview, "r1"}
    assert view |> element("#unreview-r2") |> render_click() =~ "Review cleared."
    assert_received {:review, "r2", "unreview"}
  end

  test "ledger: add, edit (supersede), pin, reject proposal", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.LedgerLive, session: %{"tid" => "t1"})
    view |> form("#ledger-add", %{"type" => "decision", "text" => " use pg ", "body" => ""}) |> render_submit()
    assert_received {:add, "t1", "use pg", "decision", nil}
    assert view |> form("#ledger-add", %{"text" => "  "}) |> render_submit() =~ "Write the note first."
    refute_received {:add, _, _, _, _}
    view |> element("#edit-e2") |> render_click()
    view |> form("#supersede-e2", %{"text" => "no force push to main"}) |> render_submit()
    assert_received {:supersede, "e2", "no force push to main"}
    refute has_element?(view, "#supersede-e2")
    view |> element("#pin-e2") |> render_click()
    assert_received {:lstatus, "e2", "pin"}
    view |> element("#lreject-e1") |> render_click()
    assert_received {:lstatus, "e1", "reject"}
  end

  test "watches: stop watching, edit schedule", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.WatchesLive, session: %{"tid" => "t1"})
    view |> element("#remove-w1") |> render_click()
    assert_received {:remove, "w1"}
    html = view |> form("#wedit-w1", %{"every" => "5m", "timeout" => ""}) |> render_submit()
    assert_received {:edit, "w1", %{"every" => "5m"}}
    assert html =~ "Edit failed"
    assert view |> form("#wedit-w1", %{}) |> render_submit() =~ "Nothing to change."
  end

  test "inbox: open items, urgent first; continue, snooze, dismiss; no dismiss on asks", %{conn: conn} do
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.InboxLive, session: %{})
    assert html =~ "rate limit" and html =~ "which gpu?"
    refute html =~ "gone"
    assert :binary.match(html, "rate limit") < :binary.match(html, "which gpu?")
    refute has_element?(view, "#dismiss-i2")
    refute has_element?(view, "#continue-i2")
    view |> element("#continue-i1") |> render_click()
    assert_received {:continue, "i1", "t1"}
    view |> element("#snooze-i2") |> render_click()
    assert_received {:snooze, "i2", 1.0}
    assert view |> element("#dismiss-i1") |> render_click() =~ "Dismissed."
    assert_received {:dismiss, "i1"}
  end

  test "human inbox store hides dismissed and future-snoozed items" do
    alias PoliankaWeb.InboxLive.Human
    :ok = Human.dismiss("a")
    :ok = Human.snooze("b", System.os_time(:second) + 3600)
    :ok = Human.snooze("c", System.os_time(:second) - 10)
    m = Human.all()
    assert Human.hidden?(m, "a") and Human.hidden?(m, "b")
    refute Human.hidden?(m, "c") or Human.hidden?(m, "d")
    rows = for id <- ~w(a b c d), do: %{"id" => id, "state" => "open"}
    assert Enum.map(PoliankaWeb.InboxLive.visible(rows, m), & &1["id"]) == ~w(c d)
  end
end
