defmodule PoliankaWeb.ChatCardsTest do
  @moduledoc "Asks of any session bubble up to the topic manager's chat (root page), with decided lines."
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Fixtures
  alias PoliankaWeb.Read.Timeline
  alias PoliankaWeb.SessionLive.Components
  @endpoint PoliankaWeb.Endpoint

  defmodule StubActions do
    def answer_ask(id, ans, opts),
      do:
        (
          send(:persistent_term.get(:cc_test_pid), {:act, :answer, id, ans, opts})
          {:ok, "c1"}
        )
  end

  setup_all do
    Fixtures.start_core()

    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64),
        server: false
      )
    )

    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    Application.delete_env(:polianka, :test_web_read)
    Application.put_env(:polianka, :test_web_actions, StubActions)
    on_exit(fn -> Application.delete_env(:polianka, :test_web_actions) end)
    :ok
  end

  setup do
    :persistent_term.put(:cc_test_pid, self())
    ids = Fixtures.seed_topic(transcript: 0)
    u = System.unique_integer([:positive])
    start = "a_start#{u}"
    done = "a_done#{u}"
    gone = "a_gone#{u}"

    evs = [
      Fixtures.ev(ids.child, "ask.created", %{
        "id" => start,
        "node" => ids.child,
        "takeaway" => "Start reviewer",
        "irreversible_class" => "access",
        "access" => %{"op" => "start"},
        "kind" => "start",
        "status" => "open",
        "options" => [%{"id" => "start", "label" => "Start"}, %{"id" => "cancel", "label" => "Cancel"}]
      }),
      Fixtures.ev(ids.child, "ask.created", %{
        "id" => done,
        "node" => ids.child,
        "takeaway" => "Write to /data",
        "irreversible_class" => "access",
        "status" => "open",
        "options" => [%{"id" => "allow", "label" => "Allow"}, %{"id" => "deny", "label" => "Deny"}]
      }),
      Fixtures.ev(ids.child, "ask.created", %{
        "id" => gone,
        "node" => ids.child,
        "takeaway" => "Old question",
        "status" => "open",
        "options" => ["x"]
      })
    ]

    {:ok, _} = Polianka.EventStore.append(Fixtures.store(), ids.topic, evs, 5_000)
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
    {:ok, Map.merge(ids, %{start: start, done: done, gone: gone, conn: conn})}
  end

  test "select: root collects every session's open asks, others only their own" do
    asks = [
      %{"id" => "a1", "node" => "c1", "status" => "open", "created_at" => "2"},
      %{"id" => "a2", "node" => "c2", "status" => "open", "created_at" => "1"},
      %{"id" => "a1", "node" => "c1", "status" => "open", "created_at" => "2"},
      %{
        "id" => "a3",
        "node" => "c1",
        "status" => "answered",
        "answer" => "allow",
        "closed_at" => "5",
        "irreversible_class" => "access",
        "takeaway" => "T",
        "options" => [%{"id" => "allow", "label" => "Allow"}]
      },
      %{"id" => "a4", "node" => "c2", "status" => "cancelled", "closed_at" => "6", "kind" => "start", "takeaway" => "S"}
    ]

    root = Timeline.select(asks, "r", true)
    assert Enum.map(root.open, & &1["id"]) == ["a2", "a1"]
    assert Enum.map(root.decided, & &1["id"]) == ["a4", "a3"]
    assert Timeline.outcome(Enum.at(root.decided, 1)) == {"✓ Access", "T", "Allow"}
    assert {"✓ Start", "S", "cancelled"} = Timeline.outcome(hd(root.decided))

    child = Timeline.select(asks, "c1", false)
    assert Enum.map(child.open, & &1["id"]) == ["a1"]
    assert child.decided == []
  end

  test "load reads the topic's asks for the root (real projection)", ids do
    assert {:ok, %{open: open}} = Timeline.load(ids.root, ids.topic, true)
    got = Enum.map(open, & &1["id"])
    for a <- [ids.ask, ids.access_ask, ids.start], do: assert(a in got)
    assert Timeline.kind(Enum.find(open, &(&1["id"] == ids.start))) == :start
    assert Timeline.kind(Enum.find(open, &(&1["id"] == ids.access_ask))) == :access

    assert {:ok, %{open: mine}} = Timeline.load(ids.root, ids.topic, false)
    assert mine == []
  end

  test "a child's access and Start cards carry the child's node and topic", ids do
    {:ok, %{open: open}} = Timeline.load(ids.root, ids.topic, true)
    html = Enum.map_join(open, fn a -> render_component(&Components.ask_card/1, a: a, tid: ids.topic) end)

    assert html =~ "🔑 Access request"
    assert html =~ "▶ Start session"
    assert html =~ ~s(phx-value-answer="allow")
    assert html =~ ~s(phx-value-answer="start")
    refute html =~ ~s(phx-value-answer="edit")
    assert html =~ ~s(phx-value-node="#{ids.child}")
    assert html =~ ~s(phx-value-topic="#{ids.topic}")
    assert html =~ ~s(name="node" value="#{ids.child}")
  end

  test "decided outcome renders as one muted line" do
    html =
      render_component(&Components.ask_outcome/1,
        a: %{
          "id" => "a9",
          "status" => "answered",
          "answer" => ~s({"choice":"deny"}),
          "irreversible_class" => "access",
          "takeaway" => "Write to /data",
          "options" => [%{"id" => "deny", "label" => "Deny"}]
        }
      )

    assert html =~ ~s(id="askd-a9")
    assert html =~ "muted"
    assert html =~ "✓ Access"
    assert html =~ "Write to /data → <b>Deny</b>"
    refute html =~ "<button"
  end

  # needs the session_live.ex glue (Timeline.load in load_asks, node/topic in the "answer" event)
  @tag :glue
  test "root page shows the child's asks, answers go with the child's node/topic; child page unchanged", ids do
    {:ok, lv, _html} = live(ids.conn, "/n/#{ids.root}")
    html = render(lv)
    # inline in the transcript, no Decisions rail
    assert html =~ ~s(id="cask-#{ids.access_ask}")
    assert html =~ ~s(id="cask-#{ids.start}")
    refute html =~ "qrail"

    lv |> element(~s(#cask-#{ids.start} button[phx-value-answer="start"])) |> render_click()
    assert_receive {:act, :answer, aid, "start", opts}
    assert aid == ids.start
    assert opts[:node] == ids.child
    assert opts[:topic] == ids.topic

    {:ok, _lv, chtml} = live(ids.conn, "/n/#{ids.child}")
    assert chtml =~ ~s(id="ask-#{ids.access_ask}")
    refute chtml =~ "askd-"
  end

  @tag :glue
  test "root transcript shows the child's ask inline, with who asked", ids do
    {:ok, lv, _} = live(ids.conn, "/n/#{ids.root}")
    html = render(lv)
    assert html =~ ~s(id="e-card-ask-#{ids.access_ask}")
    assert html =~ ~s(id="cask-#{ids.access_ask}")
    if p = System.get_env("CARDS_SHOT"), do: File.write!(p, html)
  end

  test "cards interleave by time; older cards stay out of a partial page, except open asks, which go last" do
    e = fn id, ts -> %{"entry_id" => id, "ts" => ts, "kind" => "assistant"} end
    card = fn id, ts, st -> %{kind: "card", entry_id: id, ts: ts, _card: :ask, row: %{"status" => st}, from: "x"} end
    entries = [e.("e1", "2026-11-21T10:00:00Z"), e.("e2", "2026-11-21T12:00:00Z")]

    cards = [
      card.("old-done", "2026-11-21T09:00:00Z", "answered"),
      card.("old-open", "2026-11-21T08:00:00Z", "open"),
      card.("mid", "2026-11-21T11:00:00Z", "answered")
    ]

    ids = fn l -> Enum.map(l, &(&1[:entry_id] || &1["entry_id"])) end
    assert ids.(Timeline.merge(entries, cards, complete: false, open_last: true)) == ["e1", "mid", "e2", "old-open"]
    assert ids.(Timeline.merge(entries, cards, complete: true)) == ["old-open", "old-done", "e1", "mid", "e2"]
    assert PoliankaWeb.SessionLive.card_lo(entries, "cur") == Timeline.tkey("2026-11-21T10:00:00Z")
    assert PoliankaWeb.SessionLive.card_lo(entries, nil) == 0
    # a refresh that brought nothing new must not dump every card at the bottom
    assert Timeline.merge([], cards, complete: false) == []
  end
end
