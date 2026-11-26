defmodule Polianka.Core.ProposalsRevisingTest do
  @moduledoc "B50: the Edit tap sets a proposal's revising lock, which lapses after 10 minutes."
  use ExUnit.Case, async: true
  alias Polianka.Projection.{Db, Proposals}

  defp ev(type, p, ts),
    do: %{
      "id" => type <> ts,
      "type" => type,
      "topic" => "t",
      "node" => "mgr",
      "ts" => ts,
      "received_at" => ts,
      "payload" => p
    }

  setup do
    st =
      Proposals.session_proposed(
        Polianka.Projection.new(),
        ev(
          "session.proposed",
          %{"proposal" => "p1", "name" => "w", "parent" => "mgr", "ask" => "a1", "body" => %{}},
          "2024-11-20T00:00:00Z"
        )
      )

    %{st: st}
  end

  test "Edit locks Start; the lock expires after 10 minutes", %{st: st} do
    st =
      Proposals.ask_answered(
        st,
        ev(
          "ask.answered",
          %{"ask" => "a1", "answer" => %{"option" => "edit", "text" => "smaller"}},
          "2024-11-20T00:01:00Z"
        )
      )

    row = Db.get(st, "proposals", "p1")
    assert row["revising"] == 1
    assert Proposals.revising?(row, "2024-11-20T00:05:00Z")
    refute Proposals.revising?(row, "2024-11-20T00:11:01Z")
  end

  test "other answers and other asks leave it alone", %{st: st} do
    st = Proposals.ask_answered(st, ev("ask.answered", %{"ask" => "a1", "answer" => "start"}, "2024-11-20T00:01:00Z"))
    st = Proposals.ask_answered(st, ev("ask.answered", %{"ask" => "zz", "answer" => "edit"}, "2024-11-20T00:01:00Z"))
    refute Proposals.revising?(Db.get(st, "proposals", "p1"), "2024-11-20T00:02:00Z")
  end
end
