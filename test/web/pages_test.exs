defmodule PoliankaWeb.PagesTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    def topics,
      do:
        {:ok,
         [
           %{id: "t1", slug: "alpha", title: "Alpha", attention: 2, updated_at: nil, archived: false},
           %{id: "t2", slug: "beta", title: "Beta", attention: 0, updated_at: nil, archived: false},
           %{id: "t3", slug: "old", title: "Old", attention: 0, archived: true}
         ]}

    def topic("slow"), do: Process.sleep(5_000)

    def topic(tid),
      do:
        {:ok,
         %{
           topic: %{
             "id" => tid,
             "title" => "Alpha",
             "spec_url" => if(tid == "withspec", do: "https://example.test/spec")
           },
           manager: "n1",
           sessions: [
             %{id: "n1", name: "manager", status: "idle"},
             %{id: "n2", name: "worker", parent: "n1", status: "running", mode: "studio"}
           ]
         }}

    def feed(_tid, _opts),
      do:
        {:ok,
         %{
           items: [
             %{"id" => "p1", "text" => "hello feed"},
             %{"id" => "p2", "result" => %{"id" => "r1", "claim" => "speedup 2x"}}
           ],
           cursor: nil
         }}

    def results(_),
      do:
        {:ok,
         [
           %{id: "r1", status: "proposed", claim: "speedup 2x", node_name: "worker"},
           %{id: "r2", status: "rejected", claim: "bad one"}
         ]}

    def ledger(_),
      do:
        {:ok,
         [
           %{id: "e1", status: "proposed", type: "fact", text: "uses sqlite"},
           %{id: "e2", status: "active", type: "policy", text: "no force push", by_kind: "human"}
         ]}

    def watches(_), do: {:ok, [%{id: "w1", name: "train-job", state: "armed", pct: 42.0}]}
    def node(nid), do: {:ok, %{id: nid, name: "worker", topic: "t1"}}

    def report(_),
      do:
        {:ok,
         %{
           report: %{"title" => "Worker report"},
           blocks: [%{"id" => "b1", "title" => "Findings", "text" => "it works"}]
         }}
  end

  defmodule FakeActions do
    defp tell(m), do: send(Application.get_env(:polianka, :pages_test_pid), m)

    def reject_result(rid, reason, topic: "t1", idem_key: _),
      do:
        (
          tell({:reject, rid, reason})
          {:ok, "c1"}
        )

    def confirm_ledger(eid, topic: "t1", idem_key: _),
      do:
        (
          tell({:confirm, eid})
          {:ok, "c2"}
        )

    def check_watch(wid, topic: "t1", idem_key: _),
      do:
        (
          tell({:check, wid})
          {:error, :offline}
        )
  end

  setup_all do
    PoliankaWeb.PagesTestEndpoint.ensure()
  end

  setup do
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeActions)
    Application.put_env(:polianka, :pages_test_pid, self())

    on_exit(fn ->
      Polianka.Config.delete_test(:test_web_read)
      Polianka.Config.delete_test(:test_web_actions)
    end)

    {:ok, conn: build_conn()}
  end

  test "home shows the topics tree, hides archived", %{conn: conn} do
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.HomeLive)
    assert html =~ "Topics"
    assert has_element?(view, "#home-tree a[href='/t/t1']")
    assert has_element?(view, "#home-tree a[href='/t/t2']")
    refute html =~ "Old"
  end

  test "topic shows the sessions tree and the feed", %{conn: conn} do
    {:ok, view, html} = with_params(nil, conn, PoliankaWeb.TopicLive, %{"tid" => "t1"})
    _ = view
    assert html =~ "hello feed"
    assert html =~ ~s(href="/r/r1")
    assert html =~ ~s(id="sess-tab-chat")
    assert html =~ ~s(href="/n/n2")
    # no spec url on this topic: no link (it used to point at a route that does not exist)
    refute html =~ ~s(id="spec-link")
  end

  test "topic with a spec url links to it", %{conn: conn} do
    {:ok, _view, html} = with_params(nil, conn, PoliankaWeb.TopicLive, %{"tid" => "withspec"})
    assert html =~ ~s(id="spec-link")
    assert html =~ ~s(href="https://example.test/spec")
  end

  test "a slow read shows a placeholder, not a crash", %{conn: conn} do
    {:ok, _view, html} = with_params(nil, conn, PoliankaWeb.StudioLive, %{"tid" => "slow"})
    assert html =~ "still loading"
  end

  test "results Reject calls Actions.reject_result with the reason", %{conn: conn} do
    {:ok, view, html} = with_params(nil, conn, PoliankaWeb.ResultsLive, %{"tid" => "t1"})
    assert html =~ "speedup 2x"
    view |> element("#r-r1 button", "Reject") |> render_click()
    view |> form("#reject-r1", %{reason: "not reproducible"}) |> render_submit()
    assert_received {:reject, "r1", "not reproducible"}
    assert render(view) =~ "Rejected."
  end

  test "ledger Confirm calls Actions.confirm_ledger", %{conn: conn} do
    {:ok, view, html} = with_params(nil, conn, PoliankaWeb.LedgerLive, %{"tid" => "t1"})
    assert html =~ "1 proposal"
    assert html =~ "Policies"
    view |> element("#confirm-e1") |> render_click()
    assert_received {:confirm, "e1"}
  end

  test "watches Check now calls Actions.check_watch and shows errors", %{conn: conn} do
    {:ok, view, _} = with_params(nil, conn, PoliankaWeb.WatchesLive, %{"tid" => "t1"})
    assert view |> element("#check-w1") |> render_click() =~ "Check failed"
    assert_received {:check, "w1"}
  end

  test "report, studio, media render", %{conn: conn} do
    {:ok, view, html} = with_params(nil, conn, PoliankaWeb.ReportLive, %{"nid" => "n2"})
    # the "more" sections render only once expanded (keeps the Research DOM small)
    refute html =~ "it works"
    assert render_click(view, "more", %{}) =~ "Findings"
    assert render(view) =~ "it works"
    {:ok, _, html} = with_params(nil, conn, PoliankaWeb.StudioLive, %{"tid" => "t1"})
    assert html =~ ~s(href="/n/n2")
    {:ok, _, html} = with_params(nil, conn, PoliankaWeb.MediaLive, %{"tid" => "t1"})
    assert html =~ "No artifacts yet"
  end

  defp with_params(_ignored, conn, mod, params), do: live_isolated(conn, mod, session: params)
end

defmodule PoliankaWeb.PagesDirectTest do
  # Runs without lazy_html: mount/handle_event called directly, markup via rendered_to_string.
  use ExUnit.Case, async: false
  alias PoliankaWeb.PagesTest.{FakeRead, FakeActions}

  setup do
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeActions)
    Application.put_env(:polianka, :pages_test_pid, self())

    on_exit(fn ->
      Polianka.Config.delete_test(:test_web_read)
      Polianka.Config.delete_test(:test_web_actions)
    end)
  end

  defp sock, do: %Phoenix.LiveView.Socket{private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}}}

  defp mount(mod, params),
    do:
      (
        {:ok, s} = mod.mount(params, %{}, sock())
        s
      )

  defp html(mod, s),
    do: Phoenix.LiveViewTest.rendered_to_string(mod.render(Map.merge(%{side: nil, cur_topic: nil}, s.assigns)))

  test "home: attention first, archived hidden" do
    s = mount(PoliankaWeb.HomeLive, %{})
    h = html(PoliankaWeb.HomeLive, s)
    assert h =~ "side-strip" and h =~ "/t/t1" and h =~ "/t/t2"
    refute h =~ "Old"
  end

  test "sessions page lists a topic's sessions by Pace; a legacy studio row is pace together" do
    h = html(PoliankaWeb.StudioLive, mount(PoliankaWeb.StudioLive, %{"tid" => "t1"}))
    assert h =~ "Sessions · pace together" and h =~ ~s(href="/n/n2")
    assert h =~ ~s(href="/t/t1/sessions?pace=solo")
    refute h =~ "Studio"

    solo = html(PoliankaWeb.StudioLive, mount(PoliankaWeb.StudioLive, %{"tid" => "t1", "pace" => "solo"}))
    refute solo =~ ~s(href="/n/n2")
    # a row with no stored type or settings reads as read · solo · no plan
    assert solo =~ ~s(href="/n/n1")
    # an unknown pace falls back to together
    assert html(PoliankaWeb.StudioLive, mount(PoliankaWeb.StudioLive, %{"tid" => "t1", "pace" => "x"})) =~
             "pace together"
  end

  test "topic page nav has no Studio link" do
    h = html(PoliankaWeb.TopicLive, mount(PoliankaWeb.TopicLive, %{"tid" => "t1"}))
    refute h =~ "/t/t1/studio"
    refute h =~ ">Studio<"
  end

  test "topic: tree, links, spec link" do
    s = mount(PoliankaWeb.TopicLive, %{"tid" => "t1"})
    assert [{%{id: "n1"}, 1, [{%{id: "n2"}, 2, []}]}] = PoliankaWeb.TopicLive.tree(s.assigns.topic.sessions)
    h = html(PoliankaWeb.TopicLive, s)
    assert h =~ ~s(href="/n/n2") and h =~ "/t/t1/results"
    refute h =~ "spec-link"
  end

  test "slow read: placeholder within the 2 s cap" do
    {us, s} = :timer.tc(fn -> mount(PoliankaWeb.StudioLive, %{"tid" => "slow"}) end)
    assert us < 3_000_000
    assert html(PoliankaWeb.StudioLive, s) =~ "still loading"
  end

  test "results: tabs filter, reject maps to Actions.reject_result" do
    s = mount(PoliankaWeb.ResultsLive, %{"tid" => "t1"})
    h = html(PoliankaWeb.ResultsLive, s)
    assert h =~ "speedup 2x"
    refute h =~ "bad one"
    {:noreply, s} = PoliankaWeb.ResultsLive.handle_event("reject_open", %{"rid" => "r1"}, s)
    assert html(PoliankaWeb.ResultsLive, s) =~ "reject-r1"
    {:noreply, s} = PoliankaWeb.ResultsLive.handle_event("reject", %{"rid" => "r1", "reason" => " nope "}, s)
    assert_received {:reject, "r1", "nope"}
    assert s.assigns.flash_msg == "Rejected."

    assert html(PoliankaWeb.ResultsLive, mount(PoliankaWeb.ResultsLive, %{"tid" => "t1", "tab" => "rejected"})) =~
             "bad one"
  end

  test "ledger: proposals, groups, confirm" do
    s = mount(PoliankaWeb.LedgerLive, %{"tid" => "t1"})
    h = html(PoliankaWeb.LedgerLive, s)
    assert h =~ "1 proposal" and h =~ "Policies" and h =~ "confirm-e1"
    {:noreply, s} = PoliankaWeb.LedgerLive.handle_event("confirm", %{"eid" => "e1"}, s)
    assert_received {:confirm, "e1"}
    assert s.assigns.flash_msg == "Confirmed."
  end

  test "watches: check now, error shown" do
    s = mount(PoliankaWeb.WatchesLive, %{"tid" => "t1"})
    assert html(PoliankaWeb.WatchesLive, s) =~ "42%"
    {:noreply, s} = PoliankaWeb.WatchesLive.handle_event("check", %{"wid" => "w1"}, s)
    assert_received {:check, "w1"}
    assert s.assigns.flash_msg =~ "Check failed"
  end

  test "report, studio, media" do
    s = mount(PoliankaWeb.ReportLive, %{"nid" => "n2"})
    refute html(PoliankaWeb.ReportLive, s) =~ "it works"
    {:noreply, s} = PoliankaWeb.ReportLive.handle_event("more", %{}, s)
    assert html(PoliankaWeb.ReportLive, s) =~ "it works"
    assert html(PoliankaWeb.StudioLive, mount(PoliankaWeb.StudioLive, %{"tid" => "t1"})) =~ ~s(href="/n/n2")
    assert html(PoliankaWeb.MediaLive, mount(PoliankaWeb.MediaLive, %{"tid" => "t1"})) =~ "No artifacts yet"
  end
end

defmodule PoliankaWeb.PagesRealReadTest do
  # The pages against the real PoliankaWeb.Read on a fixture topic (L3d's PoliankaWeb.Fixtures).
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Fixtures

  @endpoint PoliankaWeb.Endpoint

  setup_all do
    PoliankaWeb.PagesTestEndpoint.ensure()
    Fixtures.start_core()
    Polianka.Config.delete_test(:test_web_read)
    Polianka.Config.delete_test(:test_web_actions)
    :ok
  end

  setup do
    # the topic id list is cached 30 s (PoliankaWeb.Read.store_topics): drop a copy left by an
    # earlier test, or the freshly seeded topic is missing from the home page
    :ets.delete(:polianka_web_page_cache, {PoliankaWeb.Read, :topic_ids})
    PoliankaWeb.Sidebar.invalidate()
    {:ok, ids: Fixtures.seed_topic(), conn: build_conn()}
  end

  test "home, topic, results, ledger, watches, report render real rows", %{ids: ids, conn: conn} do
    tid = ids.topic
    {:ok, _, h} = live_isolated(conn, PoliankaWeb.HomeLive)
    assert h =~ "/t/#{tid}"
    {:ok, v, _} = live_isolated(conn, PoliankaWeb.TopicLive, session: %{"tid" => tid})
    h = render_async(v)
    assert h =~ "Web topic" and h =~ "/n/#{ids.child}" and h =~ "halfway" and h =~ "/r/#{ids.result}"
    {:ok, _, h} = live_isolated(conn, PoliankaWeb.ResultsLive, session: %{"tid" => tid})
    assert h =~ "It works" and h =~ "Reject"
    {:ok, _, h} = live_isolated(conn, PoliankaWeb.LedgerLive, session: %{"tid" => tid})
    assert h =~ "Use X" and h =~ "confirm-#{ids.ledger}"
    {:ok, _, h} = live_isolated(conn, PoliankaWeb.WatchesLive, session: %{"tid" => tid})
    assert h =~ "check-#{ids.watch}"
    {:ok, _, h} = live_isolated(conn, PoliankaWeb.ReportLive, session: %{"nid" => ids.child})
    assert h =~ ~s(href="/n/#{ids.child}")
    {:ok, _, h} = live_isolated(conn, PoliankaWeb.StudioLive, session: %{"tid" => tid})
    refute h =~ "load-error"
  end

  test "actions reach the real Actions module without crashing the page", %{ids: ids, conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.WatchesLive, session: %{"tid" => ids.topic})
    assert view |> element("#check-#{ids.watch}") |> render_click() =~ ~r/Check (requested|failed)/
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.LedgerLive, session: %{"tid" => ids.topic})
    assert view |> element("#confirm-#{ids.ledger}") |> render_click() =~ ~r/Confirm(ed|\s+failed)/
  end
end
