defmodule Polianka.PageCacheReplayTest do
  @moduledoc """
  Step 7 measurement: times the computes behind the PageCache keys ({:topic,tid}, {:cards,nid}, {:report,nid},
  {:jb,nid}) on a byte copy of dev/data/replay/core.db (never the live data dir), reading from the topic tables
  (the topic projection lives in them; `replay_ms` is the restore + replay of the whole topic). Writes `<out>/page_cache_replay.json` (p50/p99 ms per key and topic) to the directory in
  PAGE_CACHE_OUT (default tmp). Run: `PAGE_CACHE_OUT=... mix test test/bench/page_cache_replay_test.exs --only replay`.
  """
  use ExUnit.Case, async: false

  alias Polianka.{EventStore, ReadTiming, Topic}
  alias Polianka.Topic.{Tables, TableSync}
  alias PoliankaWeb.Fixtures
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.Read.{Jobs, Timeline}

  @moduletag :replay
  @moduletag timeout: 3_600_000
  @runs 15
  @topics 6

  defp replay_core do
    [
      System.get_env("POLIANKA_REPLAY_DIR"),
      Path.expand("../../dev/data/replay", __DIR__),
      Path.expand("../../../../../dev/data/replay", __DIR__)
    ]
    |> Enum.filter(& &1)
    |> Enum.map(&Path.join(&1, "core.db"))
    |> Enum.find(&File.exists?/1)
  end

  defp time(f) do
    for _ <- 1..@runs do
      {us, _} = :timer.tc(f)
      us / 1000
    end
    |> ReadTiming.percentiles()
  end

  test "compute time of each PageCache key from the tables" do
    src = replay_core() || flunk("no dev/data/replay/core.db copy")
    Fixtures.start_core()
    dir = Fixtures.tmp_dir!("pe_pcbench")
    File.cp!(src, Path.join(dir, "core.db"))
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"pcbench_store_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    if Process.whereis(Tables) == nil, do: start_supervised!({Tables, nil})
    cfg = Application.get_env(:polianka, Polianka.Topic) |> Keyword.put(:store_name, name)
    Application.put_env(:polianka, Polianka.Topic, cfg)

    tids =
      EventStore.topics(name)
      |> Enum.map(&{&1, EventStore.last_seq(name, &1)})
      |> Enum.sort_by(&elem(&1, 1), :desc)
      |> Enum.take(@topics)

    out =
      for {tid, last} <- tids do
        {t_start, _} =
          :timer.tc(fn ->
            {:ok, _} = Topic.ensure_started(tid)
            {:ok, _} = Topic.projection_state(tid)
          end)

        {:ok, proj} = Topic.projection_state(tid)
        mism = for t <- Polianka.Projection.Schema.tables(), r = TableSync.parity(proj, t), r != :ok, do: {t, r}
        # the table-backed projection against a plain in-memory fold of every stored event of the topic
        {map_us, map_dump} =
          :timer.tc(fn -> name |> stored(tid) |> Polianka.Parity.fold() |> Polianka.Projection.dump() end)

        same? =
          Polianka.Parity.canonical_json(Polianka.Projection.dump(proj)) == Polianka.Parity.canonical_json(map_dump)

        mism = if same?, do: mism, else: [{:map_fold, :differs} | mism]

        sessions =
          Tables.rows(tid, "sessions")
          |> then(fn
            {:ok, r} -> r
            r -> r
          end)
          |> List.wrap()

        root = Enum.find(sessions, &(&1["is_root"] in [1, true])) || List.first(sessions) || %{}
        nid = root["id"]

        keys = %{"ets" => measure(tid, nid)}
        tp = Polianka.Topic.TablesParity.report(:tables, tid)
        node_reads = node_reads(tid, sessions)

        %{
          topic: tid,
          parity_mismatches: length(mism) + length(tp.diffs),
          tables_parity: tp,
          node_reads: node_reads,
          mismatch: inspect(mism, limit: 5),
          events: last,
          sessions: length(sessions),
          replay_ms: t_start / 1000,
          map_fold_ms: map_us / 1000,
          ets_words: :ets.info(Tables.ensure(tid), :memory),
          keys: keys
        }
      end

    path = Path.join(System.get_env("PAGE_CACHE_OUT") || dir, "page_cache_replay.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(out))
    assert out != []
    assert Enum.all?(out, &(&1.parity_mismatches == 0)), inspect(Enum.map(out, & &1.mismatch))
  end

  # one sample per call: the node-level reads (a session row, the session rows, the slim rows, a row's table select)
  defp node_reads(tid, sessions) do
    ids = sessions |> Enum.map(& &1["id"]) |> Enum.take(200)

    samples = fn f ->
      for _ <- 1..5, id <- ids, do: elem(:timer.tc(fn -> f.(id) end), 0) / 1000
    end

    %{
      "calls" => length(ids) * 5,
      "row" => ReadTiming.percentiles(samples.(&Tables.row(tid, "sessions", &1))),
      "rows" => ReadTiming.percentiles(samples.(fn _ -> Tables.rows(tid, "sessions") end)),
      "slim_rows" => ReadTiming.percentiles(samples.(fn _ -> Tables.slim_rows(tid, "sessions") end))
    }
  end

  defp measure(tid, nid) do
    %{
      "topic" => time(fn -> read_page(:topic, [tid, [slim: true]]) end),
      "cards" => nid && time(fn -> Timeline.cards(nid, tid, true) end),
      "report" => nid && time(fn -> Pages.read(:report, [nid]) end),
      "jb" => time(fn -> Jobs.subagents(tid) end)
    }
  end

  defp stored(store, topic) do
    Stream.unfold(0, fn after_seq ->
      case EventStore.read(store, topic, after_seq, 250) do
        {:ok, []} -> nil
        {:ok, rows} -> {rows, List.last(rows)["seq"]}
      end
    end)
    |> Enum.concat()
  end

  defp read_page(f, args), do: PoliankaWeb.Components.Data.read(f, args)
end
