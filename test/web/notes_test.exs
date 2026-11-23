defmodule PoliankaWeb.SessionLive.NotesNoticeTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.Notes

  for t <- ["[polianka.mode] Mode changed: default → plan. Your access is unchanged.",
            "[polianka.studio_undo] Lili undid your turn 2: a.ex is back.",
            "[polianka.ledger_refresh] [polianka] ledger",
            "[polianka watch guard] blocked rm -rf",
            "[re: result r1 v2] [polianka] Lili accepted your result r1: \"x\".",
            "[2026-01-01T00:00:00Z] [from boss] hi",
            "[2026-01-01T00:00:00Z] ✔ w1 complete: done"] do
    test "notice, not a user bubble: #{t}" do
      assert {[_], ""} = Notes.harness_split(unquote(t))
    end
  end

  test "labels" do
    assert %{label: "mode"} = Notes.harness_view("[polianka.mode] x") |> Map.take([:label])
    assert %{label: "watch guard"} = Notes.harness_view("[polianka watch guard] x") |> Map.take([:label])
  end

  test "multi-paragraph notice inside a batch does not leak into the bubble" do
    text = "[polianka] settle a\n\ndetails of a\n\n[polianka] settle b\n\nwhat should I do next?"
    {notes, human} = Notes.harness_split(text)
    assert length(notes) == 2
    assert human == "what should I do next?"
  end

  test "plain Lili text stays a bubble" do
    assert {[], "hello\n\nworld"} = Notes.harness_split("hello\n\nworld")
  end
end
