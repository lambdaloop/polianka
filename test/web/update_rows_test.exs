defmodule PoliankaWeb.UpdateRowsTest do
  # claims-only chunk C: hub-written deploy / reload lines are one quiet row in the chat, not a claim card
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.ReportLive.Model
  alias PoliankaWeb.Read.Timeline

  defp post(id, node, take, at),
    do: %{
      "id" => id,
      "node" => node,
      "level" => "milestone",
      "takeaway" => take,
      "text" => "✓ run (1.0s)\n\nrequested by x",
      "created_at" => at
    }

  @log [
    %{
      "post" => "d1",
      "idx" => 0,
      "blob" => "sha256:" <> String.duplicate("b", 64),
      "kind" => "file",
      "mime" => "text/plain",
      "name" => "act.log",
      "caption" => "log act_1"
    }
  ]

  test "update_row reads a hub action line as one short line and flags a failure" do
    [ok] =
      Model.chat_items([post("d1", "m", "deploy 3a6c597 ✓ healthy (42s)", "2026-11-23T10:00:00Z")], [], @log,
        notes: true
      )

    assert ok.upd == %{text: "deploy 3a6c597 · healthy · 42s", bad: false, n: 1, kind: "deploy"}

    [bad] =
      Model.chat_items(
        [post("d2", "m", "deploy 9f9f9f9 ✗ health failed → rolled back (31s)", "2026-11-23T10:05:00Z")],
        [],
        [],
        notes: true
      )

    assert bad.upd.bad and bad.upd.text == "deploy 9f9f9f9 · health failed → rolled back · 31s"

    [plain] =
      Model.chat_items([post("d3", "m", "Shipped the claims table", "2026-11-23T10:06:00Z")], [], [], notes: true)

    assert plain.upd == nil
  end

  test "a run of reloads collapses to one line with the latest text and a count; other items break the run" do
    ps = [
      post("a", "m", "hot-reload 1111111 ✓ healthy (3s)", "2026-11-23T10:00:00Z"),
      post("b", "m", "hot-reload 2222222 ✓ healthy (4s)", "2026-11-23T10:01:00Z"),
      post("c", "m", "Shipped A", "2026-11-23T10:02:00Z"),
      post("d", "m", "hot-reload 3333333 ✓ healthy (5s)", "2026-11-23T10:03:00Z")
    ]

    items = Model.chat_items(ps, [], [], notes: true)

    cards =
      Timeline.build_cards("root", true, %{asks: [], grants: [], sessions: [], items: items}, fn _ -> "manager" end)

    assert Enum.map(cards, &{&1._card, &1.row.id}) == [{:update, "b"}, {:note, "c"}, {:update, "d"}]
    assert hd(cards).row.upd.n == 2 and hd(cards).row.upd.text =~ "2222222"
  end

  test "a failed update never folds into the successes before it" do
    ps = [
      post("a", "m", "deploy 1111111 ✓ healthy (3s)", "2026-11-23T10:00:00Z"),
      post("b", "m", "deploy 2222222 ✗ health failed (4s)", "2026-11-23T10:01:00Z")
    ]

    cards =
      Timeline.build_cards(
        "root",
        true,
        %{asks: [], grants: [], sessions: [], items: Model.chat_items(ps, [], [], notes: true)},
        fn _ -> "m" end
      )

    assert Enum.map(cards, & &1.row.id) == ["a", "b"]
  end

  test "the chat renders an update row muted, amber when it failed, with ×N" do
    items =
      Model.chat_items(
        [
          post("a", "m", "hot-reload 1111111 ✓ healthy (3s)", "2026-11-23T10:00:00Z"),
          post("b", "m", "hot-reload 2222222 ✗ failed, no rollback (4s)", "2026-11-23T10:01:00Z")
        ],
        [],
        [],
        notes: true
      )

    [_, c] =
      Timeline.build_cards("root", true, %{asks: [], grants: [], sessions: [], items: items}, fn _ -> "manager" end)

    html = render_component(&PoliankaWeb.SessionLive.Components.chat_card/1, id: "cc", c: c)
    assert html =~ "cline update" and html =~ "upd-bad" and html =~ "2222222"
    refute html =~ "f-card"
  end

  test "an update post is a note, not a claim, on the report page even with a log attachment" do
    [it] =
      Model.chat_items([post("d1", "m", "deploy 3a6c597 ✓ healthy (42s)", "2026-11-23T10:00:00Z")], [], @log,
        notes: true
      )

    {cls, notes, _} = Model.classify([it], [])
    assert cls == []
    assert [%{kind: "update"}] = notes
  end
end
