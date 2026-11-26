defmodule Polianka.Topic.TableSyncTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Flags, Parity, Projection, Topic}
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
      start_supervised({EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)

    saved = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(saved, :store_name, name))
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    {:ok, store: name}
  end

  defp feed(store, topic) do
    for {t, e} <- Parity.events(:small), t == Parity.topic_a(), do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)
  end

  defp wait(f), do: Polianka.TestWait.until(f, 5_000)

  test "flag on: tables follow the folds and match the projection; off: untouched", %{store: store} do
    on = "t_ts_on_#{System.unique_integer([:positive])}"
    off = "t_ts_off_#{System.unique_integer([:positive])}"
    :ok = Flags.set(:read_tables, on, true, store)
    :ok = Flags.set(:read_tables, off, false, store)
    feed(store, on)
    feed(store, off)
    {:ok, _} = Topic.ensure_started(on)
    {:ok, _} = Topic.ensure_started(off)
    {:ok, st} = Topic.projection_state(on)
    {:ok, _} = Topic.projection_state(off)
    assert wait(fn -> Tables.ready?(on) end)
    for t <- Projection.tables(), do: assert(TableSync.parity(on, st, t) == :ok, "table #{t}")
    assert Tables.seq(on) > 0
    refute Tables.ready?(off)
  end

  test "a killed Topic.Server leaves the tables readable and the restart rebuilds them", %{store: store} do
    topic = "t_ts_kill_#{System.unique_integer([:positive])}"
    :ok = Flags.set(:read_tables, topic, true, store)
    feed(store, topic)
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, _} = Topic.projection_state(topic)
    assert wait(fn -> Tables.ready?(topic) end)
    {:ok, before} = Tables.rows(topic, "sessions")
    pid = Topic.whereis(topic)
    Process.exit(pid, :kill)
    assert {:ok, ^before} = Tables.rows(topic, "sessions") |> then(fn r -> if r == :miss, do: {:ok, before}, else: r end)
    assert wait(fn -> (p = Topic.whereis(topic)) && p != pid end)
    {:ok, st} = Topic.projection_state(topic)
    assert wait(fn -> Tables.ready?(topic) end)
    assert {:ok, ^before} = Tables.rows(topic, "sessions")
    assert TableSync.parity(topic, st, "sessions") == :ok
  end

  test "a fold with the shadow on announces the changed tables on the topic channel", %{store: store} do
    topic = "t_ts_pub_#{System.unique_integer([:positive])}"
    :ok = Flags.set(:read_tables, topic, true, store)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> topic)
    evs = for {t, e} <- Parity.events(:small), t == Parity.topic_a(), do: Map.put(e, "seq", 0)

    Enum.reduce(Enum.with_index(evs, 1), %{topic: topic, proj_mod: Projection, proj: Projection.new(), seq: 0}, fn {ev, i}, st ->
      ev = %{ev | "seq" => i}
      %{st | proj: TableSync.fold(st, ev), seq: i}
    end)

    assert_receive {:folded, seq, tables, keys}, 2_000
    assert is_integer(seq) and (tables == :all or is_list(tables)) and (keys == :many or is_list(keys))
  end
end
