defmodule Polianka.Topic.QueriesLedgerTest do
  use ExUnit.Case, async: true
  alias Polianka.Topic.Queries

  defmodule Proj do
    def rows(rows, "ledger_entries"), do: rows
  end

  defp st(n), do: %{proj_mod: Proj, proj: for(i <- 1..n, do: %{"event_rowid" => i, "text" => "L#{i}"}), topic: "t"}

  test "B233: the ledger query is paged: a page, a cursor on its last row and a more flag" do
    assert {:ok, %{"entries" => es, "cursor" => "3", "more" => true}} = Queries.query("ledger", %{"limit" => 3}, st(7))
    assert Enum.map(es, & &1["event_rowid"]) == [1, 2, 3]

    assert {:ok, %{"entries" => es, "cursor" => "7", "more" => false}} =
             Queries.query("ledger", %{"since" => "3", "limit" => 50}, st(7))

    assert length(es) == 4
  end

  test "B233: an unlimited ledger query returns at most 500 entries" do
    assert {:ok, %{"entries" => es, "cursor" => "500", "more" => true}} = Queries.query("ledger", %{}, st(600))
    assert length(es) == 500
  end
end
