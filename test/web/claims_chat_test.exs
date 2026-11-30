defmodule PoliankaWeb.ClaimsChatTest do
  # claims-only chunk D: the manager chat shows notes as muted lines, claims as one folded line, answer (key) claims as open cards; a milestone is no kind (figure = claim, else note)
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.Read.Timeline
  alias PoliankaWeb.ReportLive.Model

  defp att(post),
    do: %{
      "post" => post,
      "idx" => 0,
      "blob" => "sha256:" <> String.duplicate("a", 64),
      "kind" => "image",
      "mime" => "image/png",
      "name" => "f.png",
      "caption" => "f"
    }

  defp post(id, level, take, at, text \\ ""),
    do: %{"id" => id, "node" => "n1", "level" => level, "takeaway" => take, "text" => text, "created_at" => at}

  defp cards(root?) do
    ps = [
      post("note1", "fyi", "Checking the gap between runs", "2026-11-23T10:00:00Z", "more words"),
      post("fig1", "fyi", "Error halves with k=6", "2026-11-23T10:01:00Z"),
      post("plan1", "plan", "Plan: three runs", "2026-11-23T10:02:00Z"),
      post("mile1", "milestone", "Landed the claims table", "2026-11-23T10:03:00Z"),
      post("mile2", "milestone", "Cluster contact sheet", "2026-11-23T10:04:00Z")
    ]

    items =
      Model.chat_items(ps, [], [att("fig1"), att("mile2")], if(root?, do: [all: true, notes: true], else: [only: "n1"]))

    Timeline.build_cards("root", root?, %{asks: [], grants: [], sessions: [], items: items}, fn _ -> "hidra" end)
  end

  test "notes are muted lines; the figure post is a claim item" do
    cs = cards(true)

    assert Enum.map(cs, &{&1._card, &1.row.id}) == [
             {:note, "note1"},
             {:item, "fig1"},
             {:note, "plan1"},
             {:note, "mile1"},
             {:item, "mile2"}
           ]
  end

  test "manager chat: a claim is one folded line, a milestone without evidence a muted note, with a figure a claim" do
    [note, fig, _, mile, mile2] = cards(true)
    h = fn c -> render_component(&PoliankaWeb.SessionLive.Components.chat_card/1, id: "cc-" <> c.row.id, c: c) end
    assert h.(note) =~ "cline note"
    assert h.(note) =~ "Checking the gap"
    assert h.(fig) =~ "<details" and h.(fig) =~ "Error halves"
    assert h.(mile) =~ "cline note" and h.(mile) =~ "Landed the claims table"
    assert h.(mile2) =~ "<details" and h.(mile2) =~ "Cluster contact sheet"
  end

  test "session page keeps folding every claim card" do
    [_, fig, _, _, mile2] = cards(false)
    h = fn c -> render_component(&PoliankaWeb.SessionLive.Components.chat_card/1, id: "cc-" <> c.row.id, c: c) end
    assert h.(fig) =~ "<details" and h.(mile2) =~ "<details"
  end

  test "a narrowed or retracted claim adds a muted change line dated at that version" do
    rs = [
      %{
        "id" => "r1",
        "node" => "n1",
        "claim" => "forecast halves error",
        "created_at" => "2026-11-23T09:00:00Z",
        "status" => "accepted"
      },
      %{
        "id" => "r2",
        "node" => "n1",
        "claim" => "only on held-out flies",
        "created_at" => "2026-11-23T10:00:00Z",
        "status" => "accepted",
        "supersedes" => "r1",
        "detail" => %{"version_kind" => "narrowed", "reason" => "train flies leak"}
      },
      %{
        "id" => "r3",
        "node" => "n1",
        "claim" => "lags help",
        "created_at" => "2026-11-23T08:00:00Z",
        "status" => "accepted"
      },
      %{
        "id" => "r4",
        "node" => "n1",
        "claim" => "lags help more",
        "created_at" => "2026-11-23T08:30:00Z",
        "status" => "accepted",
        "supersedes" => "r3",
        "detail" => %{"version_kind" => "revised", "reason" => "more data"}
      }
    ]

    items = Model.chat_items([], rs, [], all: true, notes: true)
    cs = Timeline.build_cards("root", true, %{asks: [], grants: [], sessions: [], items: items}, fn _ -> "hidra" end)
    ch = Enum.filter(cs, &(&1._card == :note))
    assert [%{ts: "2026-11-23T10:00:00Z", row: %{takeaway: "claim narrowed: " <> t}}] = ch
    assert t =~ "(train flies leak)"
    html = render_component(&PoliankaWeb.SessionLive.Components.chat_card/1, id: "cc-x", c: hd(ch))
    assert html =~ "cline note muted"
  end

  test "a blob-less file keeps its post's node on the card, so it can open from its posted path" do
    legacy = %{
      "post" => "outline1",
      "idx" => 0,
      "blob" => nil,
      "kind" => "file",
      "local_path" => "dev/sessions/s1/studio/outline/v1.md",
      "meta" => %{"name" => "v1.md"}
    }

    [item] =
      Model.chat_items([post("outline1", "fyi", "outline v1", "2026-11-23T10:00:00Z")], [], [legacy], notes: true)

    assert [doc] = item.docs
    assert doc["node"] == "n1"
    assert doc["local_path"] == "dev/sessions/s1/studio/outline/v1.md"
  end
end
