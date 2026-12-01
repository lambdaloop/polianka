defmodule Polianka.Projection.StoreColsTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection.Store

  setup do
    tid = :ets.new(:store_cols, [:ordered_set, :public])

    row = fn id, topic, extra ->
      Map.merge(%{"id" => id, "topic" => topic, "status" => "idle", "cost" => 1.5}, extra)
    end

    :ets.insert(tid, {{"s", "a"}, row.("a", "t1", %{})})
    :ets.insert(tid, {{"s", "b"}, row.("b", "t2", %{})})
    :ets.insert(tid, {{"s", "c"}, row.("c", "t1", %{"status" => "working"})})
    {:ok, s: Store.new(tid), tid: tid, row: row}
  end

  test "only the asked columns of the matching rows, in key order, overlay merged", %{s: s, row: row} do
    assert Store.entries_eq_cols(s, "s", %{"topic" => "t1"}, ~w(id status)) ==
             [{"a", %{"id" => "a", "status" => "idle"}}, {"c", %{"id" => "c", "status" => "working"}}]

    s = s |> Store.del("s", "a") |> Store.put("s", "b", row.("b", "t1", %{"status" => "paused"}))
    s = Store.put(s, "s", "d", row.("d", "t2", %{}))

    assert Store.entries_eq_cols(s, "s", %{"topic" => "t1"}, ~w(id status)) ==
             [{"b", %{"id" => "b", "status" => "paused"}}, {"c", %{"id" => "c", "status" => "working"}}]
  end

  test "equals entries_eq/3 for a non-pattern value and for a row missing a column", %{s: s, tid: tid} do
    take = fn rows -> Enum.map(rows, fn {k, r} -> {k, Map.take(r, ~w(id))} end) end
    assert Store.entries_eq_cols(s, "s", %{"cost" => 1.5}, ~w(id)) == take.(Store.entries_eq(s, "s", %{"cost" => 1.5}))

    :ets.insert(tid, {{"s", "e"}, %{"id" => "e", "topic" => "t1"}})
    assert Store.entries_eq_cols(s, "s", %{"topic" => "t1"}, ~w(id status)) |> Enum.map(&elem(&1, 0)) == ~w(a c e)
  end
end
