defmodule Polianka.Projection.StoreTest do
  # `Db` on a table-backed state (`Projection.Store`: ETS rows + overlay) answers like `Db` on the plain map state.
  use ExUnit.Case, async: false

  alias Polianka.Projection
  alias Polianka.Projection.{Db, Store}
  alias Polianka.Topic.Tables

  @topic "t_store_unit"

  setup do
    tid = Tables.reset(@topic)
    Tables.ready(@topic, 0)
    on_exit(fn -> Tables.drop(@topic) end)
    {:ok, tid: tid}
  end

  # the same writes into a map state and a store state, the store's overlay committed to ETS between steps
  defp both(tid, steps) do
    map = Enum.reduce(steps, Projection.new(), fn f, st -> f.(st) end)
    store = Enum.reduce(steps, Projection.new_store(tid), fn f, st -> f.(st) end)
    {map, store}
  end

  defp commit(%{tables: %Store{ov: ov}} = st, topic) do
    rows = for {t, m} <- ov, {k, r} <- m, do: {t, k, if(r == :del, do: :delete, else: {:put, Map.delete(r, "_rowid")})}
    Tables.write(topic, rows, 1)
    Projection.clear_overlay(st)
  end

  test "reads, filters and writes match the map state", %{tid: tid} do
    steps = [
      &Db.replace(&1, "sessions", %{"id" => "s1", "topic" => "a", "status" => "idle", "parent" => nil}),
      &Db.replace(&1, "sessions", %{"id" => "s2", "topic" => "a", "status" => "busy", "parent" => "s1"}),
      &Db.replace(&1, "sessions", %{"id" => "s3", "topic" => "b", "status" => "idle", "parent" => nil}),
      &Db.update(&1, "sessions", "s1", %{"status" => "busy"}),
      &Db.update_where(&1, "sessions", fn r -> r["topic"] == "b" end, %{"status" => "done"}),
      &Db.delete(&1, "sessions", "s2")
    ]

    {map, store} = both(tid, steps)

    for t <- ["sessions"] do
      assert Db.all(store, t) |> Enum.sort_by(& &1["id"]) == Db.all(map, t) |> Enum.sort_by(& &1["id"])
      assert Db.table(store, t) == Db.table(map, t)
    end

    assert Db.where_eq(store, "sessions", %{"topic" => "a"}) |> Enum.map(& &1["id"]) == ["s1"]
    assert Db.where_eq(store, "sessions", %{"status" => "done", "topic" => "b"}) |> Enum.map(& &1["id"]) == ["s3"]
    assert Db.get(store, "sessions", "s2") == nil
    refute Db.exists?(store, "sessions", "s2")
  end

  test "writes stay in the overlay until committed, a committed row is read from ETS", %{tid: tid} do
    st = Projection.new_store(tid) |> Db.replace("sessions", %{"id" => "s1", "topic" => "a"})
    assert Db.get(st, "sessions", "s1")["topic"] == "a"
    assert {:ok, []} = Tables.rows(@topic, "sessions")

    st = commit(st, @topic)
    assert st.tables.ov == %{}
    assert Db.get(st, "sessions", "s1")["topic"] == "a"
    assert {:ok, [%{"id" => "s1"}]} = Tables.rows(@topic, "sessions")

    # a delete in the overlay hides the committed row, then the commit removes it
    st = Db.delete(st, "sessions", "s1")
    assert Db.get(st, "sessions", "s1") == nil
    assert Db.all(st, "sessions") == []
    assert {:ok, [_]} = Tables.rows(@topic, "sessions")
    commit(st, @topic)
    assert {:ok, []} = Tables.rows(@topic, "sessions")
  end

  test "a state is a value: the one a failed reducer was given is unchanged", %{tid: tid} do
    st = Projection.new_store(tid) |> Db.replace("sessions", %{"id" => "s1", "topic" => "a"})
    before = st

    # what Projection.apply does with a raising reducer: the new state is dropped, the given one stays
    _ =
      try(
        do: st |> Db.update("sessions", "s1", %{"topic" => "b"}) |> then(fn _ -> raise "boom" end),
        rescue: (_ -> :skipped)
      )

    assert st == before
    assert Db.get(st, "sessions", "s1")["topic"] == "a"
  end

  test "the one table without a primary key keeps its rowid as the key", %{tid: tid} do
    add = fn st, status ->
      {st, n} = Db.next_rowid(st, "ledger_status_log")
      Db.replace(st, "ledger_status_log", %{"_rowid" => n, "entry" => "e1", "status" => status})
    end

    st = Projection.new_store(tid) |> add.("open") |> add.("closed")

    rows = Db.all(st, "ledger_status_log")
    assert Enum.map(rows, & &1["_rowid"]) |> Enum.sort() == [1, 2]
    st = commit(st, @topic)
    # committed rows carry no _rowid in ETS (like Projection.rows/2), the rowid stays their key
    assert Db.entries(st, "ledger_status_log") |> Enum.map(&elem(&1, 0)) == [1, 2]
    assert Db.all(st, "ledger_status_log") |> Enum.all?(&(not Map.has_key?(&1, "_rowid")))
  end
end
