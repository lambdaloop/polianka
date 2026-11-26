defmodule Polianka.Topic.TablesTest do
  use ExUnit.Case, async: false
  alias Polianka.{Parity, Projection}
  alias Polianka.Projection.Changes
  alias Polianka.Topic.{Tables, TableSync}

  setup do
    if Process.whereis(Tables) == nil, do: start_supervised!(Tables)
    topic = "t_tables_#{System.unique_integer([:positive])}"
    on_exit(fn -> if Process.whereis(Tables), do: Tables.drop(topic) end)
    {:ok, topic: topic}
  end

  defp numbered(pairs, topic) do
    pairs
    |> Enum.filter(&(elem(&1, 0) == topic))
    |> Enum.with_index(1)
    |> Enum.map(fn {{t, e}, i} -> e |> Map.put("topic", t) |> Map.put("seq", i) |> Map.put("rowid", i) end)
  end

  # every table of the store-backed fold equals the plain map fold
  defp tables_equal_map(topic, map_proj) do
    for t <- Projection.tables() do
      assert {:ok, rows} = Tables.rows(topic, t)
      assert rows == Projection.rows(map_proj, t), "table #{t} differs after the fold"
    end
  end

  # every event of the synthetic streams: the store-backed fold (reducers on the overlay, committed to ETS per event)
  # equals the plain map projection
  test "store-backed fold equals the map projection after every event", %{topic: topic} do
    for stream <- [:small, {:big, 60}], tp <- [Parity.topic_a(), Parity.topic_b()] do
      events = stream |> Parity.events() |> numbered(tp)
      store = Projection.new_store(Tables.reset(topic))
      Tables.ready(topic, 0)

      Enum.reduce(events, {store, Projection.new()}, fn ev, {sp, mp} ->
        sp = TableSync.fold(%{topic: topic, proj_mod: Projection, proj: sp, seq: ev["seq"]}, ev)
        mp = Projection.apply(mp, ev)
        tables_equal_map(topic, mp)
        assert Tables.seq(topic) == ev["seq"]
        assert sp.tables.ov == %{}
        {sp, mp}
      end)
    end
  end

  test "apply_with_changes leaves no tracking key and matches apply/2", %{topic: _} do
    events = Parity.events(:small) |> numbered(Parity.topic_a())
    {a, _} = Enum.reduce(events, {Projection.new(), nil}, fn ev, {p, _} -> Changes.apply_with_changes(p, ev) end)
    b = Enum.reduce(events, Projection.new(), &Projection.apply(&2, &1))
    refute Map.has_key?(a.aux, :__changes)
    assert Projection.dump(a) == Projection.dump(b)
  end

  test "incremental finalize equals the full finalize after every event" do
    events = Parity.events(:small) |> numbered(Parity.topic_a())

    Enum.reduce(events, Projection.new(), fn ev, p ->
      {p, _} = Changes.apply_with_changes(p, ev)
      full = Projection.finalize(p)

      for t <- ~w(sessions topics topic_ingest) do
        assert Projection.Db.all(p, t) |> Enum.sort() == Projection.Db.all(full, t) |> Enum.sort(),
               "#{t} after #{ev["type"]}"
      end

      p
    end)
  end

  test "rows come back in primary key order, rows by key, slim sessions, deletes", %{topic: topic} do
    proj = Parity.fold_pairs(Parity.events(:small) |> Parity.only(Parity.topic_a()))
    Tables.rebuild(topic, Changes.snapshot(proj), 9)
    assert {:ok, sessions} = Tables.rows(topic, "sessions")
    assert sessions == Projection.rows(proj, "sessions")
    [first | _] = sessions
    assert {:ok, ^first} = Tables.row(topic, "sessions", first["id"])
    assert {:ok, nil} = Tables.row(topic, "sessions", "nope")
    assert {:ok, slim} = Tables.slim_rows(topic, "sessions")
    assert length(slim) == length(sessions)
    refute Enum.any?(slim, &Map.has_key?(&1, "effective_access"))
    assert :miss = Tables.slim_rows(topic, "asks")
    Tables.write(topic, [{"sessions", first["id"], :delete}], 10)
    assert {:ok, nil} = Tables.row(topic, "sessions", first["id"])
    assert {:ok, s2} = Tables.slim_rows(topic, "sessions")
    assert length(s2) == length(sessions) - 1
    assert {:ok, [_ | _]} = Tables.select(topic, "sessions", [{:"=/=", {:map_get, "id", :"$1"}, first["id"]}])
  end

  test "an unknown or not ready topic answers :miss; tables outlive nothing they do not own", %{topic: topic} do
    assert :miss = Tables.rows(topic, "sessions")
    Tables.ensure(topic)
    assert :miss = Tables.rows(topic, "sessions")
    Tables.rebuild(topic, [], 1)
    assert {:ok, []} = Tables.rows(topic, "sessions")
    Tables.unready(topic)
    assert :miss = Tables.row(topic, "sessions", "x")
  end
end
