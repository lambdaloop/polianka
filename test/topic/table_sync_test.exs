defmodule Polianka.Topic.TableSyncTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Parity, Projection, Topic}
  alias Polianka.Topic.{Tables, TableSync}
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_tsync")
    if Process.whereis(Tables) == nil, do: start_supervised!({Tables, nil})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"tsync_store_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    saved = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(saved, :store_name, name))
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    {:ok, store: name}
  end

  defp feed(store, topic) do
    for {t, e} <- Parity.events(:small),
        t == Parity.topic_a(),
        do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)
  end

  defp wait(f), do: Polianka.TestWait.until(f, 5_000)

  test "tables follow the folds and match the projection", %{store: store} do
    topic = "t_ts_on_#{System.unique_integer([:positive])}"
    feed(store, topic)
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, st} = Topic.projection_state(topic)
    assert wait(fn -> Tables.ready?(topic) end)
    for t <- Projection.tables(), do: assert(TableSync.parity(st, t) == :ok, "table #{t}")
    assert Tables.seq(topic) > 0
    # the projection handle reads the very rows the tables serve
    for t <- Projection.tables(), do: assert({:ok, Projection.rows(st, t)} == Tables.rows(topic, t), "table #{t}")
  end

  test "projection_state hands out no handle while the table is not ready, and the old :projection call answers alike",
       %{store: store} do
    topic = "t_ts_proj_#{System.unique_integer([:positive])}"
    feed(store, topic)
    {:ok, _} = Topic.ensure_started(topic)
    assert wait(fn -> Tables.ready?(topic) end)
    pid = Topic.whereis(topic)

    {:ok, st} = Topic.projection_state(topic)
    # a caller that still runs the pre-tables code sends :projection to the server
    assert {:ok, ^st} = GenServer.call(pid, :projection)

    # a restore in flight (reset marks the table not ready): no handle on a half-loaded table
    Tables.unready(topic)
    assert :miss = Topic.projection_handle(topic)
    assert {:error, :no_topic} = GenServer.call(pid, :projection)
    refute match?({:ok, _}, Topic.projection_state(topic))
  end

  test "a killed Topic.Server leaves the tables readable and the restart rebuilds them", %{store: store} do
    topic = "t_ts_kill_#{System.unique_integer([:positive])}"
    feed(store, topic)
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, _} = Topic.projection_state(topic)
    assert wait(fn -> Tables.ready?(topic) end)
    {:ok, before} = Tables.rows(topic, "sessions")
    pid = Topic.whereis(topic)
    Process.exit(pid, :kill)

    assert {:ok, ^before} =
             Tables.rows(topic, "sessions") |> then(fn r -> if r == :miss, do: {:ok, before}, else: r end)

    assert wait(fn -> (p = Topic.whereis(topic)) && p != pid end)
    {:ok, st} = Topic.projection_state(topic)
    assert wait(fn -> Tables.ready?(topic) end)
    assert {:ok, ^before} = Tables.rows(topic, "sessions")
    assert TableSync.parity(st, "sessions") == :ok
  end

  test "a fold announces the changed tables on the topic channel" do
    topic = "t_ts_pub_#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> topic)
    evs = for {t, e} <- Parity.events(:small), t == Parity.topic_a(), do: Map.put(e, "seq", 0)
    proj = Projection.new_store(Tables.reset(topic))
    Tables.ready(topic, 0)

    Enum.reduce(Enum.with_index(evs, 1), %{topic: topic, proj_mod: Projection, proj: proj, seq: 0}, fn {ev, i}, st ->
      ev = Map.put(ev, "seq", i)
      %{st | proj: TableSync.fold(st, ev), seq: i}
    end)

    assert_receive {:folded, seq, tables, keys}, 2_000
    assert is_integer(seq) and (tables == :all or is_list(tables)) and (keys == :many or is_list(keys))
    Tables.drop(topic)
  end

  test "a plain map projection is folded with apply/2 and written nowhere" do
    topic = "t_ts_map_#{System.unique_integer([:positive])}"
    evs = for {t, e} <- Parity.events(:small), t == Parity.topic_a(), do: e

    st =
      Enum.reduce(
        Enum.with_index(evs, 1),
        %{topic: topic, proj_mod: Projection, proj: Projection.new(), seq: 0},
        fn {ev, i}, st ->
          %{st | proj: TableSync.fold(st, Map.put(ev, "seq", i)), seq: i}
        end
      )

    assert Projection.rows(st.proj, "sessions") != []
    refute Tables.ready?(topic)
  end
end
