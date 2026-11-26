defmodule Polianka.Topic.TablesParityTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Parity, Topic}
  alias Polianka.Topic.{Tables, TablesParity}
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_tparity")
    if Process.whereis(Tables) == nil, do: start_supervised!({Tables, nil})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"tparity_store_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    saved = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(saved, :store_name, name))
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    {:ok, store: name, dir: dir}
  end

  defp started(store) do
    topic = "t_tp_#{System.unique_integer([:positive])}"

    for {t, e} <- Parity.events(:small),
        t == Parity.topic_a(),
        do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)

    {:ok, _} = Topic.ensure_started(topic)
    {:ok, _} = Topic.projection_state(topic)
    assert Polianka.TestWait.until(fn -> Tables.ready?(topic) end, 5_000)
    topic
  end

  test "the tables match a plain replay of the stored events", %{store: store} do
    topic = started(store)
    r = TablesParity.report(:tables, topic)
    assert %{diffs: [], events: n, seq: seq} = r
    assert n > 0 and n == seq
  end

  test "a table that drifted from the events is reported, logged and counted", %{store: store, dir: dir} do
    topic = started(store)
    {:ok, [row | _]} = Tables.rows(topic, "sessions")
    seq = Tables.seq(topic)
    :ok = Tables.write(topic, [{"sessions", row["id"], :delete}], seq)

    prev = Polianka.Config.get(:parity_dir)
    Polianka.Config.put_test(:parity_dir, dir)
    on_exit(fn -> Polianka.Config.put_test(:parity_dir, prev) end)

    assert %{diffs: ["sessions" | _]} = TablesParity.run(topic)
    assert File.read!(Path.join(dir, "tables.jsonl")) =~ topic
  end

  test "sample runs one roll in N and skips otherwise", %{store: store} do
    topic = started(store)
    assert :ok = TablesParity.sample(topic, fn -> 2 end)
    assert :ok = TablesParity.sample(topic, fn -> 1 end)
  end
end
