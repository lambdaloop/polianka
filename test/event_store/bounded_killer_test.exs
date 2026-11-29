defmodule Polianka.EventStore.BoundedKillerTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Bounded

  @slow "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 50000000) SELECT count(*) FROM c"

  setup do
    {:ok, db} = Sqlite3.open(":memory:")
    on_exit(fn -> Sqlite3.close(db) end)
    %{db: db}
  end

  test "B237: a read past its budget is interrupted and answers a timeout", %{db: db} do
    assert {:error, :timeout} = Bounded.bounded_read(db, @slow, [], nil, 20)
  end

  test "B237: every killer has answered before its read returns, nothing is left in the mailbox", %{db: db} do
    for _ <- 1..300 do
      assert {:ok, [[1]]} = Bounded.bounded_read(db, "SELECT 1", [], nil, 1)
    end

    refute_received {_, :ack}
    refute_received {_, :done}
  end
end
