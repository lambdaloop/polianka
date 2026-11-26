defmodule Polianka.Upgrade.TopicServerStoreTest do
  @moduledoc """
  Topic.Server vsn 3 -> 4: the projection's tables moved from maps on the process heap into the topic's ETS table.
  A hot-loaded server handed a vsn-3 state (map projection, per-topic rows cache) must serve the same rows from the
  tables, with a store-backed projection, and drop the old cache.
  """
  use ExUnit.Case, async: false

  alias Polianka.{Parity, Projection}
  alias Polianka.Projection.Db
  alias Polianka.Topic.{Server, Tables}

  test "a vsn 3 state with a map projection becomes store-backed: same rows, tables ready, old cache gone" do
    topic = "t_up4_#{System.unique_integer([:positive])}"
    on_exit(fn -> Tables.drop(topic) end)
    pairs = Parity.events(:small) |> Parity.only(Parity.topic_a())
    map_proj = Parity.fold_pairs(pairs)
    expect = for t <- Projection.tables(), do: {t, Projection.rows(map_proj, t)}

    # the vsn-3 per-topic cache: a pdict ETS registered under {:topic_ets, topic}
    cache = :ets.new(:topic_rows_cache, [:set, :public])
    Process.put(:rows_cache, cache)
    {:ok, _} = Registry.register(Polianka.Registry, {:topic_ets, topic}, cache)

    old = %{vsn: 3, topic: topic, seq: 7, proj: map_proj}
    assert {:ok, new} = Server.code_change(3, old, [])

    assert new.vsn == 5
    assert Db.store?(new.proj)
    assert new.proj.aux == Projection.finalize(map_proj).aux
    assert Tables.ready?(topic)
    assert Tables.seq(topic) == 7
    for {t, rows} <- expect, do: assert({:ok, rows} == Tables.rows(topic, t), "table #{t}")
    for {t, rows} <- expect, do: assert(rows == Projection.rows(new.proj, t), "handle #{t}")
    assert Process.get(:rows_cache) == nil
    assert Registry.lookup(Polianka.Registry, {:topic_ets, topic}) == []
    assert :ets.info(cache) == :undefined

    # idempotent on the migrated state
    assert {:ok, ^new} = Server.code_change(4, new, [])
  end
end
