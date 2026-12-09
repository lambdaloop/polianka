defmodule PoliankaWeb.AuditUITest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    def topics, do: {:ok, [%{id: "t1", title: "Alpha", archived: false}]}
    def topic(tid), do: {:ok, %{topic: %{"id" => tid}, manager: "n1", sessions: []}}

    # the page reads ask for projected rows; these stubs ignore the options
    def table(t, tb, _opts), do: table(t, tb)

    def table("t1", "inbox_items"),
      do:
        {:ok,
         [
           %{
             "id" => "i1",
             "state" => "open",
             "source_type" => "turn_error",
             "node" => "n2",
             "takeaway" => "rate limit",
             "priority" => "now"
           },
           %{
             "id" => "i2",
             "state" => "open",
             "source_type" => "ask",
             "node" => "n2",
             "takeaway" => "which gpu?",
             "priority" => "soon"
           },
           %{"id" => "i3", "state" => "closed", "source_type" => "result", "takeaway" => "gone"},
           %{
             "id" => "i4",
             "state" => "open",
             "source_type" => "ask",
             "source_id" => "a4",
             "node" => "n2",
             "takeaway" => "run deploy?"
           },
           %{
             "id" => "i5",
             "state" => "open",
             "source_type" => "ask",
             "source_id" => "a5",
             "node" => "n2",
             "takeaway" => "which loss?"
           },
           %{"id" => "i6", "state" => "open", "source_type" => "post", "takeaway" => "fyi only"}
         ]}

    def table("t1", "asks"),
      do:
        {:ok,
         [
           %{
             "id" => "a4",
             "status" => "open",
             "kind" => "question",
             "gate" => %{"actions" => ["run"]},
             "options" => [%{"id" => "approve", "label" => "Approve"}, %{"id" => "deny", "label" => "Deny"}]
           },
           %{
             "id" => "a5",
             "status" => "open",
             "kind" => "question",
             "body" => "mse is faster",
             "recommended" => "mse",
             "options" => [%{"id" => "mse", "label" => "MSE"}, %{"id" => "l1", "label" => "L1"}]
           },
           %{
             "id" => "a6",
             "status" => "answered",
             "kind" => "question",
             "takeaway" => "batch size?",
             "node" => "n2",
             "closed_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
             "answer" => %{"option" => "b64"},
             "options" => [%{"id" => "b64", "label" => "64"}]
           }
         ]}

    def table("t1", "sessions"), do: {:ok, [%{"id" => "n2", "name" => "trainer"}]}

    def message_status(nid, opts) do
      rows = :persistent_term.get({__MODULE__, :ms}, [])
      send(Application.get_env(:polianka, :pages_test_pid), {:ms_read, nid, opts[:ids]})
      {:ok, Enum.filter(rows, &(&1["cmd_id"] in opts[:ids]))}
    end

    def results(_),
      do:
        {:ok, [%{id: "r1", status: "proposed", claim: "speedup 2x"}, %{id: "r2", status: "accepted", claim: "ok one"}]}

    def ledger(_),
      do:
        {:ok,
         [
           %{id: "e1", status: "proposed", type: "fact", text: "uses sqlite"},
           %{id: "e2", status: "active", type: "policy", text: "no force push"}
         ]}

    def watches(_), do: {:ok, [%{id: "w1", name: "train-job", state: "armed"}]}
  end

  defmodule FakeActions do
    defp tell(m), do: send(Application.get_env(:polianka, :pages_test_pid), m)

    def accept_result(rid, o),
      do:
        (
          tell({:accept, rid, o[:topic]})
          {:ok, "c"}
        )

    def request_review(rid, _),
      do:
        (
          tell({:rreview, rid})
          {:ok, "c"}
        )

    def review_result(rid, st, _),
      do:
        (
          tell({:review, rid, st})
          {:ok, "c"}
        )

    def add_ledger(tid, text, o),
      do:
        (
          tell({:add, tid, text, o[:type], o[:body]})
          {:ok, "c"}
        )

    def supersede_ledger(eid, text, _),
      do:
        (
          tell({:supersede, eid, text})
          {:ok, "c"}
        )

    def ledger_status(eid, op, _),
      do:
        (
          tell({:lstatus, eid, op})
          {:ok, "c"}
        )

    def remove_watch(wid, _),
      do:
        (
          tell({:remove, wid})
          {:ok, "c"}
        )

    def edit_watch(wid, patch, _),
      do:
        (
          tell({:edit, wid, patch})
          {:error, :offline}
        )

    def continue_inbox(iid, o),
      do:
        (
          tell({:continue, iid, o[:topic]})
          {:ok, "c"}
        )

    def retry_command(cid, o),
      do:
        (
          tell({:retry, cid, o[:topic]})
          {:ok, cid}
        )

    def dismiss_inbox(iid, _),
      do:
        (
          tell({:dismiss, iid})
          {:ok, "c"}
        )

    def snooze_inbox(iid, o),
      do:
        (
          tell({:snooze, iid, o[:hours]})
          {:ok, "c"}
        )

    def answer_ask(aid, ans, o),
      do:
        (
          tell({:answer, aid, ans["option"], o[:topic]})
          {:ok, "c"}
        )
  end

  setup_all do
    PoliankaWeb.PagesTestEndpoint.ensure()
  end

  setup do
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeActions)
    Application.put_env(:polianka, :pages_test_pid, self())
    path = Path.join(System.tmp_dir!(), "inbox_human_#{System.unique_integer([:positive])}.json")
    Polianka.Config.put_test(:inbox_human_path, path)

    on_exit(fn ->
      File.rm(path)
      for k <- [:test_web_read, :test_web_actions, :inbox_human_path], do: Application.delete_env(:polianka, k)
    end)

    {:ok, conn: build_conn()}
  end

  test "results: no accept/review buttons (accepted by default), undo review", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.ResultsLive, session: %{"tid" => "t1", "tab" => "all"})
    refute has_element?(view, "#accept-r1")
    refute has_element?(view, "#rreview-r1")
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

  test "inbox: a sent resume shows its real message state and Resend when it was not sent", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({FakeRead, :ms}) end)
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.InboxLive, session: %{})
    view |> element("#continue-i1") |> render_click()
    assert_received {:ms_read, "n2", ["c"]}
    # no row yet: sending
    assert has_element?(view, "#sent-c.pend-sending", "sending")
    refute has_element?(view, "#resend-c")

    :persistent_term.put({FakeRead, :ms}, [%{"cmd_id" => "c", "state" => "delivered"}])
    send(view.pid, {:events, [%{"type" => "input.delivered", "node" => "n2"}]})
    assert render(view) =~ "Resume sent · delivered"
    assert has_element?(view, "#sent-c.pend-delivered")

    :persistent_term.put({FakeRead, :ms}, [%{"cmd_id" => "c", "state" => "failed", "reason" => "x"}])
    send(view.pid, {:events, [%{"type" => "command.result"}]})
    assert has_element?(view, "#sent-c.pend-failed", "not sent")
    view |> element("#resend-c") |> render_click()
    assert_received {:retry, "c", "t1"}
  end

  test "inbox: open items, urgent first; continue, snooze, dismiss; no dismiss on asks", %{conn: conn} do
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.InboxLive, session: %{})
    assert html =~ "rate limit" and html =~ "which gpu?"
    refute html =~ "gone"
    # Decide cards come before Problems (spec 2.5)
    assert :binary.match(html, "which gpu?") < :binary.match(html, "rate limit")
    refute has_element?(view, "#dismiss-i2")
    refute has_element?(view, "#continue-i2")
    view |> element("#continue-i1") |> render_click()
    assert_received {:continue, "i1", "t1"}
    view |> element("#snooze-i2") |> render_click()
    assert_received {:snooze, "i2", 1.0}
    assert view |> element("#dismiss-i1") |> render_click() =~ "Dismissed."
    assert_received {:dismiss, "i1"}
  end

  test "needs you: card types, approve group with allow all, answered lines, non-blocking hidden", %{conn: conn} do
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.InboxLive, session: %{})
    refute html =~ "fyi only"
    if p = System.get_env("DUMP_HTML"), do: File.write!(p, html)
    assert has_element?(view, "#nd-quiet")
    assert has_element?(view, "#nd-approve #ii-i4")
    assert has_element?(view, "#ans-i5-mse.primary", "recommended")
    assert has_element?(view, "#ii-i5 .nd-why", "mse is faster")
    assert has_element?(view, "#nd-answered #done-a6", "→ 64")
    view |> element("#ans-i5-l1") |> render_click()
    assert_received {:answer, "a5", "l1", "t1"}
    view |> element("#allow-all") |> render_click()
    assert_received {:answer, "a4", "approve", _}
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
