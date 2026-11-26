defmodule PoliankaWeb.AgentMsgFoldTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.SessionLive.{Components, Notes}

  defp custom(text),
    do: %{entry_id: "x1", kind: "custom", body: %{custom_type: "polianka.msg", text: text, ts: "2026-11-22T18:00:00Z"}}

  test "manager → child message folds to one line with sender, receiver and first line" do
    html =
      render_component(&Components.entry/1,
        id: "e-x1",
        e: custom("[from jcode (manager)] Thanks, noted.\nSecond line with detail."),
        me: "jobs-dialog-a"
      )

    assert html =~ ~s(<details class="entry mnr mnr-msg")
    refute html =~ " open"
    assert html =~ "jcode (manager) → jobs-dialog-a · Thanks, noted."
    assert html =~ "Second line with detail."
  end

  test "child → manager message folds, sender parsed from the polianka prefix" do
    t =
      ~s{[polianka] message from polianka-elixir (child; reply with hub_send to "polianka-elixir"): ready to hot-load abc123\nmore}

    nv = Notes.view("custom", "polianka.msg", t)
    assert nv.kind == :minor and nv.from == "polianka-elixir" and nv.summary == "ready to hot-load abc123"
    html = render_component(&Components.entry/1, id: "e-x1", e: custom(t), me: "jcode")
    assert html =~ "polianka-elixir → jcode · ready to hot-load abc123"
  end

  test "a relay of Lili's words stays unfolded" do
    nv = Notes.view("custom", "polianka.msg", "[from jcode (manager)] Lili 17:48: idle workers out of the count")
    assert nv.kind == :note

    html =
      render_component(&Components.entry/1,
        id: "e-x1",
        e: custom("[from jcode (manager)] Lili 17:48: idle workers out of the count")
      )

    assert html =~ "fold-note" and html =~ "Message from jcode (manager)"
    assert html =~ ~r/<details[^>]*fold-note[^>]*open/
  end

  test "cards show unfolded by default; an open ask stays open" do
    it = %{
      id: "r9",
      kind: "result",
      level: "result",
      key: true,
      takeaway: "Count 20/20",
      text: "",
      at: "2026-11-22T15:00:00Z",
      figures: [],
      tables: [],
      files: [],
      docs: [],
      status: "accepted",
      metrics: [],
      confidence: nil,
      imgs: [],
      vids: [],
      full: true,
      older_items: [],
      supersedes: 0
    }

    html = render_component(&Components.chat_card/1, id: "c1", c: %{_card: :item, row: it, from: "tester", ts: it.at})
    refute html =~ ~r/<details[^>]*fold-card/
    assert html =~ "Count 20/20" and html =~ ~s(phx-click="pop")
    post = %{it | id: "p9", kind: "post", level: "fyi", key: false}
    html = render_component(&Components.chat_card/1, id: "c3", c: %{_card: :item, row: post, from: "tester", ts: it.at})
    assert html =~ ~r/<details[^>]*fold-card[^>]*data-fold/
    assert html =~ ~r/<details[^>]*fold-card[^>]*\sopen/

    ask = %{
      "id" => "a1",
      "status" => "open",
      "takeaway" => "Deploy?",
      "options" => [%{"id" => "yes", "label" => "Deploy"}]
    }

    html =
      render_component(&Components.chat_card/1,
        id: "c2",
        c: %{_card: :ask, row: ask, from: "b", ts: "2026-11-22T15:00:00Z"}
      )

    assert html =~ ~r/<details[^>]*fold-ask[^>]*open/
  end

  test "a user row delivered from an agent renders as a folded msg, not Lili's words" do
    t = ~s{[polianka] message from kid (reply with hub_send to "kid"):\nall green\nmore}

    html =
      render_component(&Components.entry/1,
        id: "e-u1",
        e: %{entry_id: "u1", kind: "user", body: %{text: t, ts: "2026-11-23T01:12:34Z"}},
        me: "jcode"
      )

    assert html =~ "mnr-msg"
    assert html =~ "kid → jcode · all green"
  end
end
