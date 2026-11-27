defmodule PoliankaWeb.PendingLandedTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive

  # 15:20-15:28: Lili's sends landed once in jcode, but their user rows began with the manager prompt
  # refresh, so the pending bubble never matched: it showed next to the real row, then "unconfirmed"
  test "a pending send clears when its row carries notices before her text" do
    now = System.system_time(:millisecond)
    p = %{idem: "web-1", text: "For compaction it shouldn't really be necessary ", at: now}

    row =
      "[polianka prompt_refresh] Your ledger card and presence changed... </polianka_presence>\n\nFor compaction it shouldn't really be necessary"

    assert SessionLive.pend_landed?(p, row, now + 2_000)
    assert SessionLive.pend_landed?(p, "For compaction it shouldn't really be necessary", nil)
    # an older row that only contains the words does not clear a new send
    refute SessionLive.pend_landed?(%{p | text: "Yeah"}, "Yeah, and also this", now - 60_000)
    refute SessionLive.pend_landed?(%{p | text: "  "}, "anything", now)
  end

  # a bubble restored from the browser (no :at, keeps :sent_at) never matched the row jcode joined it into,
  # so it stayed "queued · waiting for the agent's tool call to finish" for hours
  test "a restored bubble clears when jcode joined it into a later row, never for an earlier or short one" do
    now = System.system_time(:millisecond)
    p = %{idem: "web-2", text: "please also check the journal", sent_at: now - 3_600_000}
    joined = "[Lili · 2026-11-25 08:00Z] first thing\n\n[Lili · 2026-11-25 08:00Z] please also check the journal"
    assert SessionLive.pend_landed?(p, joined, now - 3_500_000)
    refute SessionLive.pend_landed?(p, joined, now - 7_200_000)
    refute SessionLive.pend_landed?(%{p | text: "ok"}, "ok, and more", now - 3_500_000)
  end

  # jcode writes the user row while it acknowledges a send: a slow ack stamps the row before the send's clock,
  # by more than the default window, and the bubble never matched it (it stayed beside the real row)
  test "a row stamped before the send clears within the configured slack, not beyond it" do
    now = System.system_time(:millisecond)
    p = %{idem: "web-3", text: "slow ack", at: now}
    row_15s_early = now - 15_000
    refute SessionLive.pend_landed?(p, "slow ack", row_15s_early)

    Polianka.Config.put_test(:pend_row_slack_ms, 30_000)
    assert SessionLive.pend_landed?(p, "slow ack", row_15s_early)
    refute SessionLive.pend_landed?(p, "slow ack", now - 45_000)
  end
end
