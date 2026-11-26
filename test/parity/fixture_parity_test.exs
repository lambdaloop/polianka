defmodule Polianka.FixtureParityTest do
  @moduledoc """
  The scrubbed slice of a real core.db (`test/fixtures/parity/core_small.db`, built by
  `scripts/build_parity_fixture.py`): every topic folded plain, by `Topic.Server` replay and by a
  restore from a half checkpoint, plus the global fold against `Core.ToolHandler`. The golden holds a
  digest per topic, so a change to what any projection holds fails here. `mix parity.full --db COPY`
  runs the same on a whole copy of core.db (PE_PARITY_DB).
  """
  use ExUnit.Case, async: false

  alias Polianka.Core.ToolHandler
  alias Polianka.{EventStore, Parity, Projection, Topic}
  alias PoliankaWeb.Fixtures

  @moduletag timeout: 1_800_000
  @fixture Path.expand("../fixtures/parity/core_small.db", __DIR__)

  setup_all do
    Fixtures.start_core()
    saved = Application.get_env(:polianka, Polianka.Topic)
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    :ok
  end

  setup do
    src = System.get_env("PE_PARITY_DB") || @fixture
    dir = Fixtures.tmp_dir!("pe_parity_fx")
    File.cp!(src, Path.join(dir, "core.db"))
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"parity_fx_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    cfg = Application.get_env(:polianka, Polianka.Topic) |> Keyword.put(:store_name, name)
    Application.put_env(:polianka, Polianka.Topic, cfg)
    {:ok, store: name, src: src}
  end

  defp read_all(store, topic) do
    Stream.unfold(0, fn after_seq ->
      case EventStore.read(store, topic, after_seq, 500) do
        {:ok, []} -> nil
        {:ok, rows} -> {rows, List.last(rows)["seq"]}
      end
    end)
    |> Enum.concat()
  end

  defp topics(store), do: store |> EventStore.topics() |> Enum.sort()

  defp digest(dump), do: :crypto.hash(:sha256, Parity.canonical_json(dump)) |> Base.encode16(case: :lower)

  defp stop_topic(topic) do
    with pid when is_pid(pid) <- Topic.whereis(topic) do
      try do
        GenServer.stop(pid, :normal, 30_000)
      catch
        :exit, _ -> :ok
      end

      Polianka.TestWait.until(fn -> Topic.whereis(topic) == nil end, 5_000)
    end
  end

  defp topic_dump(topic) do
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, st} = Topic.projection_state(topic)
    Projection.dump(st)
  end

  test "every topic: plain fold, Topic.Server replay and checkpoint restore agree", %{store: store, src: src} do
    ts = topics(store)
    assert ts != []

    digests =
      for {topic, i} <- Enum.with_index(ts, 1), into: %{} do
        plain = store |> read_all(topic) |> Parity.fold() |> Projection.dump()
        assert Parity.canonical_json(topic_dump(topic)) == Parity.canonical_json(plain), "topic #{i}: replay differs"
        stop_topic(topic)
        assert {seq, _} = EventStore.checkpoint_get(store, Topic.Server.ckpt_key(topic)), "topic #{i}: stop wrote no checkpoint"
        assert is_integer(seq)
        assert Parity.canonical_json(topic_dump(topic)) == Parity.canonical_json(plain), "topic #{i}: restore differs"
        stop_topic(topic)
        {"topic_#{i}", digest(plain)}
      end

    if src == @fixture do
      case Parity.check_golden("core_small_topics", %{digests: Enum.map(digests, fn {k, v} -> %{topic: k, sha: v} end)}) do
        :ok -> :ok
        {:diff, text} -> flunk(text)
      end
    end
  end

  test "Core.ToolHandler's global projection equals the plain fold of every event", %{store: store, src: src} do
    all = for topic <- topics(store), e <- read_all(store, topic), do: e
    plain = all |> Enum.sort_by(& &1["rowid"]) |> Parity.fold() |> Projection.dump()
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"parity_fx_handler_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({ToolHandler, name: name, store: store, checkpoint: false}, id: name)
    handler = name |> GenServer.call(:projection, 600_000) |> Projection.dump()
    assert digest(handler) == digest(plain), "tool handler differs from the plain fold"
    if src == @fixture, do: assert(Parity.check_golden("core_small_global", %{digests: [%{topic: "global", sha: digest(handler)}]}) == :ok)
  end
end
