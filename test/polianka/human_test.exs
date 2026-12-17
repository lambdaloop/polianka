defmodule Polianka.HumanTest do
  use ExUnit.Case, async: true

  alias Polianka.Config
  alias Polianka.Human
  alias Polianka.Session.Server.Msg

  test "unset: agents read the user, the UI says you, headers say User" do
    Config.put_test(:user_display_name, "")
    assert Human.name() == nil

    assert Human.sub("Lili approved it. Ask Lili, then read Lili's notes.") ==
             "The user approved it. Ask the user, then read the user's notes."

    assert Human.sub("- Lili decides\n**Lili** is away") == "- The user decides\n**The user** is away"
    assert Human.ui_sub("waiting on Lili's answer. Lili can undo") == "waiting on your answer. You can undo"
    assert Human.sub("[Lili · 2026-12-15 14:09Z] hi") == "[User · 2026-12-15 14:09Z] hi"
  end

  test "the stored lowercase token and other words are left alone" do
    Config.put_test(:user_display_name, "")
    assert Human.sub(~s({"by":"lili"} Lilian Lilis)) == ~s({"by":"lili"} Lilian Lilis)
  end

  test "a configured name replaces the written one, and Lili changes nothing" do
    Config.put_test(:user_display_name, "Ann")
    assert Human.sub("Ask Lili. Lili's call.") == "Ask Ann. Ann's call."
    assert Human.ui_sub("Ask Lili") == "Ask Ann"
    Config.put_test(:user_display_name, "Lili")
    text = "Ask Lili. [Lili · 2026-12-15 14:09Z]"
    assert Human.sub(text) == text
  end

  test "long text with multibyte characters before a name" do
    Config.put_test(:user_display_name, "")
    text = String.duplicate("é·ü ", 40) <> "so Lili"
    assert Human.sub(text) == String.duplicate("é·ü ", 40) <> "so the user"
  end

  test "the message header round-trips whatever the name" do
    for name <- ["", "Ann Lee", "Lili"] do
      Config.put_test(:user_display_name, name)
      marked = Msg.lili_mark("hello", "2026-12-15T14:09:00Z")
      assert marked == "[#{Human.header_name()} · 2026-12-15 14:09Z]\nhello"
      assert Human.header?(marked)
      assert Msg.lili_mark(marked) == marked
      assert String.replace(marked, Human.header_re(), "") == "hello"
    end
  end

  test "agent-facing session text goes through sub, human messages get the header" do
    Config.put_test(:user_display_name, "")
    assert Msg.wire_text(%{"actor" => "system", "text" => "Lili approved"}) == "The user approved"

    assert Msg.wire_text(%{"actor" => "lili", "text" => "hi", "at" => "2026-12-15T14:09:00Z"}) ==
             "[User · 2026-12-15 14:09Z]\nhi"
  end
end
