defmodule PoliankaWeb.ReportHeaderTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.ReportLive.Model

  test "state word is computed from status, open asks and the last report reason" do
    assert Model.state_word("working", 0, nil) == "Running"
    assert Model.state_word("waiting_watch", 0, nil) == "Running"
    assert Model.state_word("working", 1, nil) == "Waiting on you"
    assert Model.state_word("needs_you", 0, nil) == "Waiting on you"
    assert Model.state_word("errored", 0, nil) == "Errored"
    assert Model.state_word("idle", 0, "blocked") == "Blocked"
    assert Model.state_word("complete", 0, nil) == "Done"
    assert Model.state_word("stopped", 0, "done") == "Done"
    assert Model.state_word("stopped", 0, "errored") == "Errored"
    assert Model.state_word("stopped", 0, nil) == "Stopped"
    assert Model.state_word("idle", 0, nil) == "Idle"
  end

  test "et formats US Eastern with DST" do
    assert Model.et("2026-11-23T20:31:07.671Z") == "Nov 23 15:31"
    assert Model.et("2026-07-04T16:05:00Z") == "Jul 4 12:05"
    assert Model.et("2026-03-08T06:59:00Z") == "Mar 8 01:59"
    assert Model.et("2026-03-08T07:00:00Z") == "Mar 8 03:00"
    assert Model.et("2026-11-01T05:59:00Z") == "Nov 1 01:59"
    assert Model.et("2026-11-01T06:00:00Z") == "Nov 1 01:00"
    assert Model.et(nil) == nil
    assert Model.et("junk") == nil
  end

  defp raw(revs, results) do
    %{
      node: %{"id" => "s1", "name" => "s1", "status" => "working", "last_activity_at" => "2026-11-21T12:00:00Z"},
      report: %{
        "session" => "s1",
        "rev" => 2,
        "variant" => "full",
        "title" => "T",
        "result" => "It works",
        "updated_at" => "2026-11-21T10:20:00Z"
      },
      revisions: revs,
      results: results
    }
  end

  @revs [
    %{"rev" => 1, "at" => "2026-11-21T09:00:00Z", "report" => %{"result" => "It works"}},
    %{"rev" => 2, "at" => "2026-11-21T10:20:00Z", "report" => %{"result" => "It works"}}
  ]

  test "one line is stale when older than the newest claim, with its first-set time" do
    m = Model.build(raw(@revs, [%{"id" => "r1", "claim" => "newer", "created_at" => "2026-11-21T11:00:00Z"}]), "s1")
    assert m.result_at == "2026-11-21T09:00:00Z"
    assert m.stale
    assert m.state == "Running"
    assert m.as_of == "2026-11-21T12:00:00Z"
  end

  test "one line is fresh when set after the newest claim" do
    m = Model.build(raw(@revs, [%{"id" => "r1", "claim" => "older", "created_at" => "2026-11-21T08:00:00Z"}]), "s1")
    refute m.stale
  end
end
