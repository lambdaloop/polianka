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

  describe "generation counter" do
    defp gen(topic), do: :ets.lookup_element(:polianka_topic_tables, {:gen, topic}, 2, 0)

    test "a write that raises mid-way leaves the generation even and reads working", %{topic: topic} do
      tid = Tables.rebuild(topic, [{"inbox_items", 1, %{"id" => 1}}], 1)
      :ets.delete(tid)
      # the table went away between the lookup and the insert: the write raises with the counter odd
      assert_raise ArgumentError, fn -> Tables.write(topic, [{"inbox_items", 2, {:put, %{"id" => 2}}}], 2) end
      assert rem(gen(topic), 2) == 0

      # the topic comes back (a restore on a fresh table): reads answer again instead of :miss forever
      fresh = :ets.new(:fresh, [:ordered_set, :public])
      :ets.insert(:polianka_topic_tables, {{:tab, topic}, fresh})
      assert :ok = Tables.write(topic, [{"inbox_items", 3, {:put, %{"id" => 3}}}], 3)
      assert {:ok, [%{"id" => 3}]} = Tables.rows(topic, "inbox_items")
    end

    test "a bad change raises before the counter moves", %{topic: topic} do
      Tables.rebuild(topic, [{"inbox_items", 1, %{"id" => 1}}], 1)
      before = gen(topic)
      assert_raise FunctionClauseError, fn -> Tables.write(topic, [{"inbox_items", 1, :bogus}], 2) end
      assert gen(topic) == before
      assert {:ok, [%{"id" => 1}]} = Tables.rows(topic, "inbox_items")
    end

    test "a counter left odd by a killed writer is healed by the next write and by reset", %{topic: topic} do
      Tables.rebuild(topic, [{"inbox_items", 1, %{"id" => 1}}], 1)
      :ets.insert(:polianka_topic_tables, {{:gen, topic}, 7})
      assert :miss = Tables.rows(topic, "inbox_items")
      Tables.write(topic, [{"inbox_items", 2, {:put, %{"id" => 2}}}], 2)
      assert rem(gen(topic), 2) == 0
      assert {:ok, [_, _]} = Tables.rows(topic, "inbox_items")

      :ets.insert(:polianka_topic_tables, {{:gen, topic}, 9})
      Tables.rebuild(topic, [], 3)
      assert rem(gen(topic), 2) == 0
      assert {:ok, []} = Tables.rows(topic, "inbox_items")
    end

    test "a new owner settles odd counters it takes over from the heir", %{topic: topic} do
      # the meta table must have an heir, or a crash of the owner deletes it with the counter
      # own the owner and heir under this test's supervisor so that the kill below is followed by a restart
      stop_supervised(Tables)
      for m <- [Tables, Polianka.Topic.Tables.Heir], p = Process.whereis(m), do: GenServer.stop(p, :normal)
      start_supervised!(Polianka.Topic.Tables.Heir, id: :heir_own)
      start_supervised!({Tables, nil}, id: :tables_own)
      heir = Polianka.Topic.Tables.Heir.pid()
      pid = Process.whereis(Tables)
      send(pid, :heir_ensure)
      :sys.get_state(pid)
      assert :ets.info(:polianka_topic_tables, :heir) == heir
      Tables.rebuild(topic, [], 1)
      :ets.insert(:polianka_topic_tables, {{:gen, topic}, 5})
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}

      wait = fn f, n ->
        if n > 0 and Process.whereis(Tables) in [nil, pid],
          do:
            (
              Process.sleep(20)
              f.(f, n - 1)
            )
      end

      wait.(wait, 100)
      refute Process.whereis(Tables) in [nil, pid]
      assert rem(gen(topic), 2) == 0
    end
  end
end
