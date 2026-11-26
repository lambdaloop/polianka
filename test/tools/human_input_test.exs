defmodule Polianka.Tools.HumanInputTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.HumanInput, as: H

  test "norm strips reminders, the ISO prefix and collapses whitespace" do
    row = "[2026-11-22T21:12:21.753Z] fix   the\nbug <system-reminder>\nctx\n</system-reminder>"
    assert H.norm(row) == "fix the bug"
  end

  test "a wrapped host send is the host's and is consumed once; other rows are Lili's" do
    sent = H.note_send([], "[polianka] job finished")

    assert {:own, []} =
             H.classify(
               sent,
               "[2026-11-22T00:00:00Z] <system-reminder>x</system-reminder> [polianka] job finished (ok)"
             )

    assert {:human, "please continue"} = H.classify(sent, "please continue")
    assert {:own, []} = H.classify(sent, "[polianka] job finished")
    assert {:human, _} = H.classify([], "[polianka] job finished")
  end

  test "keeps the last 50 sends, 200 chars each" do
    sent = Enum.reduce(1..60, [], &H.note_send(&2, "m#{&1} " <> String.duplicate("y", 300)))
    assert length(sent) == 50
    assert String.length(hd(sent)) == 200
    assert H.note_send([], "  ") == []
  end
end
