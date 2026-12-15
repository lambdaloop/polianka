defmodule PoliankaWeb.CardsExtraTest do
  # parity rows 64, 69, 94, 98, 99, 100 (lane hub-session B)
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.SessionCards
  alias PoliankaWeb.SessionLive.Components, as: C

  defmodule StubRead do
    def ledger("t1", _opts) do
      {:ok,
       [
         %{
           "id" => "L1",
           "type" => "assumption",
           "status" => "active",
           "node" => "n1",
           "text" => "Used 4 GPUs",
           "fields" => JSON.encode!(%{"options" => [%{"id" => "o8", "label" => "8 GPUs"}]})
         },
         %{"id" => "L2", "type" => "assumption", "status" => "active", "node" => "other", "text" => "not mine"},
         %{"id" => "L3", "type" => "fact", "status" => "active", "node" => "n1", "text" => "a fact"}
       ]}
    end

    def table("t1", "intents") do
      {:ok,
       [
         %{"id" => "I1", "node" => "n1", "action" => "sbatch", "summary" => "train.sh", "outcome" => "unknown"},
         %{"id" => "I2", "node" => "n1", "action" => "rm", "outcome" => "unknown", "verdict" => "happened"},
         %{"id" => "I3", "node" => "n1", "action" => "ls", "outcome" => "ok"}
       ]}
    end
  end

  defmodule StubActions do
    defp tell(m), do: send(List.last(Process.get(:"$callers")), m)

    def keep_assumption(id, o),
      do:
        (
          tell({:keep, id, o})
          {:ok, "c"}
        )

    def override_assumption(id, o),
      do:
        (
          tell({:override, id, o})
          {:ok, "c"}
        )

    def resolve_intent(id, v, o),
      do:
        (
          tell({:intent, id, v, o})
          {:ok, "c"}
        )

    def withdraw_ask(id, o),
      do:
        (
          tell({:withdraw, id, o})
          {:ok, "c"}
        )

    def revoke_policy("bad", _o), do: {:error, :not_found}

    def revoke_policy(id, o),
      do:
        (
          tell({:revoke, id, o})
          {:ok, "c"}
        )
  end

  setup do
    Polianka.Config.put_test(:test_web_read, StubRead)
    Polianka.Config.put_test(:test_web_actions, StubActions)

    on_exit(fn ->
      Polianka.Config.delete_test(:test_web_read)
      Polianka.Config.delete_test(:test_web_actions)
    end)

    :ok
  end

  defp sock(assigns) do
    {:ok, s} = SessionCards.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = SessionCards.update(assigns, s)
    s
  end

  defp html(s),
    do: render_component(SessionCards, %{id: "sx", nid: s.assigns.nid, tid: s.assigns.tid, root: s.assigns.root})

  test "row 99/100: shows this session's active assumptions and intents in doubt only" do
    h = html(sock(%{nid: "n1", tid: "t1", root: false}))
    # one bar counts them (Review opens the rows, assumption_line_test); this session has one
    assert h =~ "1 answer I assumed<span class=\"sx-away\"> while you were away"
    refute h =~ "sx-pop-opts"
    refute h =~ "Decided while you were away" or h =~ ">Keep<"
    refute h =~ "not mine" or h =~ "a fact"
    assert h =~ "sx-in-I1" and h =~ "Didn&#39;t happen"
    refute h =~ "sx-in-I2" or h =~ "sx-in-I3"
    # the manager page sees every session's
    [n] =
      Regex.run(~r/(\d+) answers? I assumed/, html(sock(%{nid: "r", tid: "t1", root: true})), capture: :all_but_first)

    assert String.to_integer(n) > 1
  end

  test "row 99: keep / override by option / override with text call the actions and drop the card" do
    s = sock(%{nid: "n1", tid: "t1", root: false})
    {:noreply, s1} = SessionCards.handle_event("keep", %{"id" => "L1"}, s)
    assert_receive {:keep, "L1", [topic: "t1"]}
    assert s1.assigns.msg == nil
    assert MapSet.member?(s1.assigns.done, "as:L1")
    {:noreply, _} = SessionCards.handle_event("override", %{"id" => "L1", "option" => "o8"}, s)
    assert_receive {:override, "L1", [topic: "t1", option: "o8"]}
    {:noreply, s2} = SessionCards.handle_event("other", %{"id" => "L1"}, s)
    assert s2.assigns.other == "L1"
    {:noreply, s3} = SessionCards.handle_event("override", %{"lid" => "L1", "text" => "use 2"}, s2)
    assert_receive {:override, "L1", [topic: "t1", text: "use 2"]}
    assert s3.assigns.other == nil
  end

  test "row 100: resolve an intent" do
    s = sock(%{nid: "n1", tid: "t1", root: false})
    {:noreply, s1} = SessionCards.handle_event("intent", %{"id" => "I1", "verdict" => "did_not_happen"}, s)
    assert_receive {:intent, "I1", "did_not_happen", [topic: "t1"]}
    assert s1.assigns.msg == nil
  end

  test "row 94/98: withdraw an answer and revoke a grant (topic from the card, errors shown)" do
    s = sock(%{nid: "n1", tid: "t1", root: false})
    {:noreply, _} = SessionCards.handle_event("withdraw", %{"ask" => "a1", "topic" => "t9"}, s)
    assert_receive {:withdraw, "a1", [topic: "t9"]}
    {:noreply, _} = SessionCards.handle_event("revoke", %{"policy" => "p1", "topic" => ""}, s)
    assert_receive {:revoke, "p1", [topic: "t1"]}
    {:noreply, s2} = SessionCards.handle_event("revoke", %{"policy" => "bad"}, s)
    assert s2.assigns.msg =~ "Not done"
  end

  test "update re-reads only when the page or rev changes" do
    s = sock(%{nid: "n1", tid: "t1", root: false, rev: 1})
    s = %{s | assigns: Map.put(s.assigns, :assumptions, [])}
    {:ok, same} = SessionCards.update(%{nid: "n1", tid: "t1", root: false, rev: 1}, s)
    assert same.assigns.assumptions == []
    {:ok, bumped} = SessionCards.update(%{nid: "n1", tid: "t1", root: false, rev: 2}, s)
    assert length(bumped.assigns.assumptions) == 1
  end

  test "row 94: withdraw button only on an ask answered on the web" do
    base = %{"id" => "a1", "topic" => "t1", "kind" => "question", "status" => "answered", "takeaway" => "Pick one"}

    web =
      render_component(&C.ask_outcome/1, a: Map.put(base, "answer", JSON.encode!(%{"via" => "web", "text" => "yes"})))

    assert web =~ "Withdraw my answer" and web =~ ~s(phx-target="#sx") and web =~ ~s(phx-value-ask="a1")
    cli = render_component(&C.ask_outcome/1, a: Map.put(base, "answer", %{"via" => "agent", "text" => "yes"}))
    refute cli =~ "Withdraw my answer"
    open = render_component(&C.ask_outcome/1, a: Map.merge(base, %{"status" => "open"}))
    refute open =~ "Withdraw my answer"
  end

  test "row 98: a granted line has Revoke, a revoked one does not" do
    row = %{"policy_id" => "p1", "topic" => "t1", "allows" => "net:github.com", "op" => "created"}
    card = fn r -> render_component(&C.chat_card/1, id: "g1", c: %{_card: :grant, row: r, from: "s1", ts: 1}) end
    h = card.(row)
    assert h =~ "Revoke" and h =~ ~s(phx-value-policy="p1")
    refute card.(Map.put(row, "op", "revoked")) =~ ">Revoke<"
    refute card.(Map.put(row, "revoked_at", 5)) =~ ">Revoke<"
  end

  test "row 64: archived chips for the session and the topic" do
    assert render_component(&C.archived_chips/1, s: %{"archived_at" => 12}) =~ "hidden from the tree"
    assert render_component(&C.archived_chips/1, s: %{"topic_archived" => 1}) =~ "hidden from the sidebar"
    assert render_component(&C.archived_chips/1, s: %{}, root: true, topic: %{"archived_at" => 3}) =~ "archived"
    refute render_component(&C.archived_chips/1, s: %{"archived_at" => 12}, root: true) =~ "archived"
    refute render_component(&C.archived_chips/1, s: %{}) =~ "archived"
  end

  test "row 69: archive all completed wording" do
    assert PoliankaWeb.Actions.Extra.archived_text(%{"archived" => []}) == "No completed sessions to archive"
    assert PoliankaWeb.Actions.Extra.archived_text(%{"archived" => ["a", "b"]}) == "Archived 2 completed session(s)"
  end
end

defmodule PoliankaWeb.ArchiveCompletedTest do
  # row 69 against a real core
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Actions, Fixtures}
  alias Polianka.Topic

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    {:ok, Fixtures.seed_topic()}
  end

  test "archives completed non-manager sessions once, with bulk", c do
    sess = fn ->
      {:ok, rows} = PoliankaWeb.Read.table(c.topic, "sessions", [])
      Map.new(rows, &{&1["id"], &1})
    end

    assert {:ok, %{"archived" => []}} = Actions.Extra.archive_completed(c.topic)
    {:ok, _} = Topic.append(c.topic, [Fixtures.ev(c.child, "session.completed", %{"outcome" => "done"})])
    assert {:ok, %{"archived" => [id]}} = Actions.Extra.archive_completed(c.topic)
    assert id == c.child
    assert sess.()[c.child]["archived_at"] not in [nil, ""]
    assert sess.()[c.root]["archived_at"] in [nil, ""]
    assert {:ok, %{"archived" => []}} = Actions.Extra.archive_completed(c.topic)
  end
end
