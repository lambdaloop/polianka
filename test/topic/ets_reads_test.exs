defmodule Polianka.Topic.EtsReadsTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Flags, Parity, Projection, Topic}
  alias Polianka.Topic.Tables
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_ets_reads")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"ets_reads_store_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised({EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)

    if Process.whereis(Tables) == nil, do: start_supervised!({Tables, nil})
    saved = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(saved, :store_name, name))
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    {:ok, store: name}
  end

  test "ets_reads on: Topic.rows/slim_rows/row equal the process answers, and survive a stopped server", %{store: store} do
    topic = "t_er_#{System.unique_integer([:positive])}"
    :ok = Flags.set(:read_tables, topic, true, store)
    for {t, e} <- Parity.events(:small), t == Parity.topic_a(), do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, st} = Topic.projection_state(topic)
    assert Polianka.TestWait.until(fn -> Tables.ready?(topic) end, 5_000)

    old = for t <- Projection.tables(), do: {t, Topic.rows(topic, t), Topic.slim_rows(topic, t)}
    :ok = Flags.set(:ets_reads, topic, true, store)
    new = for t <- Projection.tables(), do: {t, Topic.rows(topic, t), Topic.slim_rows(topic, t)}
    assert old == new

    [s | _] = Projection.rows(st, "sessions")
    assert Topic.row(topic, "sessions", s["id"]) == {:ok, s}
    assert Topic.row(topic, "sessions", "nope") == {:ok, nil}

    pid = Topic.whereis(topic)
    :sys.suspend(pid)
    assert {:ok, _} = Topic.rows(topic, "sessions", 100)
    :sys.resume(pid)
  end
end
