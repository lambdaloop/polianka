defmodule PoliankaWeb.PendingLandedTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive

  # 15:20-15:28: Lili's sends landed once in jcode, but their user rows began with the manager prompt
  # refresh, so the pending bubble never matched: it showed next to the real row, then "unconfirmed"
  test "a pending send clears when its row carries notices before her text" do
    now = System.system_time(:millisecond)
    p = %{idem: "web-1", text: "For compaction it shouldn't really be necessary ", at: now}
    row = "[polianka prompt_refresh] Your ledger card and presence changed... </polianka_presence>\n\nFor compaction it shouldn't really be necessary"
    assert SessionLive.pend_landed?(p, row, now + 2_000)
    assert SessionLive.pend_landed?(p, "For compaction it shouldn't really be necessary", nil)
    # an older row that only contains the words does not clear a new send
    refute SessionLive.pend_landed?(%{p | text: "Yeah"}, "Yeah, and also this", now - 60_000)
    refute SessionLive.pend_landed?(%{p | text: "  "}, "anything", now)
  end
end
