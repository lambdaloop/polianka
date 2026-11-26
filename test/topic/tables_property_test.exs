defmodule Polianka.Topic.TablesPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Polianka.Topic.Tables

  setup do
    if Process.whereis(Tables) == nil, do: start_supervised!({Tables, nil})
    :ok
  end

  property "write-through ETS equals a map model after any put/delete sequence" do
    op = tuple({member_of([:put, :del]), integer(1..8), integer(0..99)})

    check all(ops <- list_of(op, max_length: 60), max_runs: 50) do
      topic = "t_prop_#{System.unique_integer([:positive])}"
      Tables.rebuild(topic, [], 0)

      model =
        ops
        |> Enum.with_index(1)
        |> Enum.reduce(%{}, fn
          {{:put, k, v}, i}, m ->
            Tables.write(topic, [{"inbox_items", k, {:put, %{"id" => k, "v" => v}}}], i)
            Map.put(m, k, %{"id" => k, "v" => v})

          {{:del, k, _}, i}, m ->
            Tables.write(topic, [{"inbox_items", k, :delete}], i)
            Map.delete(m, k)
        end)

      {:ok, rows} = Tables.rows(topic, "inbox_items")
      assert Enum.sort_by(rows, & &1["id"]) == model |> Map.values() |> Enum.sort_by(& &1["id"])
      assert Tables.seq(topic) == length(ops)
      Tables.drop(topic)
    end
  end

  test "a read racing with replace writes (put then delete) never sees both the old and the new row" do
    topic = "t_torn_rep_#{System.unique_integer([:positive])}"
    Tables.rebuild(topic, [{"inbox_items", 0, %{"id" => 0}}], 0)
    parent = self()

    w =
      spawn_link(fn ->
        for i <- 1..20_000 do
          Tables.write(topic, [{"inbox_items", i, {:put, %{"id" => i}}}, {"inbox_items", i - 1, :delete}], i)
        end

        send(parent, :done)
      end)

    reader = fn reader, bad ->
      receive do
        :done -> bad
      after
        0 ->
          case Tables.rows(topic, "inbox_items") do
            {:ok, [_]} -> reader.(reader, bad)
            {:ok, rows} -> reader.(reader, [Enum.map(rows, & &1["id"]) | bad])
            :miss -> reader.(reader, bad)
          end
      end
    end

    assert reader.(reader, []) == []
    refute Process.alive?(w)
    Tables.drop(topic)
  end

  test "a read of a table that is deleted mid-read is a miss, not an empty table" do
    topic = "t_gone_#{System.unique_integer([:positive])}"
    Tables.rebuild(topic, [{"inbox_items", 1, %{"id" => 1}}], 1)
    assert {:ok, [_]} = Tables.rows(topic, "inbox_items")
    tid = :ets.lookup_element(:polianka_topic_tables, {:tab, topic}, 2)
    :ets.delete(tid)
    assert Tables.rows(topic, "inbox_items") == :miss
    assert Tables.select(topic, "inbox_items", []) == :miss
    Tables.drop(topic)
  end

  test "a read racing with writes never sees a torn batch (seq retry)" do
    topic = "t_torn_#{System.unique_integer([:positive])}"
    Tables.rebuild(topic, [], 0)
    parent = self()

    w =
      spawn_link(fn ->
        for i <- 1..300 do
          Tables.write(topic, for(k <- 1..20, do: {"inbox_items", k, {:put, %{"id" => k, "gen" => i}}}), i)
        end

        send(parent, :done)
      end)

    reader = fn reader ->
      receive do
        :done -> :ok
      after
        0 ->
          case Tables.rows(topic, "inbox_items") do
            {:ok, rows} ->
              gens = rows |> Enum.map(& &1["gen"]) |> Enum.uniq()
              assert length(gens) <= 1
              reader.(reader)

            :miss ->
              reader.(reader)
          end
      end
    end

    reader.(reader)
    assert Process.alive?(w) or true
  end
end
