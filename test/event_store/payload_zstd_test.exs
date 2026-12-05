defmodule Polianka.EventStore.PayloadZstdTest do
  use ExUnit.Case, async: false
  alias Polianka.{Compaction, EventStore, Parity}
  alias Polianka.EventStore.{Reader, Segments}

  @moduletag :tmp_dir
  @topic "t_zs"
  @pad String.duplicate("x", 2_000)

  defp start(dir, name \\ "core.db") do
    {:ok, pid} =
      EventStore.start_link(
        path: Path.join(dir, name),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    pid
  end

  defp big(type \\ "a.x"), do: %{"type" => type, "payload" => %{"pad" => @pad}}

  defp raw(s, sql), do: elem(EventStore.pool_read(s, sql, [], 5_000), 1)

  test "a payload over 256 B is stored as a zstd blob and reads back equal", %{tmp_dir: dir} do
    s = start(dir)

    {:ok, _} =
      EventStore.append(s, @topic, [big(), %{"type" => "a.x", "payload" => %{"small" => 1}}, big("session.spawned")])

    assert [["z"], [nil], [nil]] = raw(s, "SELECT enc FROM events WHERE topic = '#{@topic}' ORDER BY seq")
    [[blob]] = raw(s, "SELECT payload FROM events WHERE topic = '#{@topic}' AND enc = 'z'")
    assert byte_size(blob) < 200
    # a build that does not know enc decodes the column as JSON and fails loudly
    assert {:error, _} = JSON.decode(blob)
    {:ok, evs} = Reader.read(s, @topic, 0, 100)
    assert Enum.map(evs, & &1["payload"]) == [%{"pad" => @pad}, %{"small" => 1}, %{"pad" => @pad}]
  end

  test "every event type of the replay fixture round trips", %{tmp_dir: dir} do
    pairs =
      {:big, 300}
      |> Parity.events()
      |> Enum.map(fn {t, e} ->
        {t,
         Map.update(
           Map.put_new(e, "payload", %{}),
           "payload",
           %{},
           &if(is_map(&1), do: Map.put(&1, "pad", @pad), else: &1)
         )}
      end)
      |> Enum.with_index()
      |> Enum.map(fn {{t, e}, i} -> {t, Map.put(e, "id", "e_#{i}")} end)

    s = start(dir)
    for {t, e} <- pairs, do: {:ok, _} = EventStore.append(s, t, [e])

    for t <- Enum.uniq(for({t, _} <- pairs, do: t)) do
      {:ok, evs} = Reader.read(s, t, 0, 100_000)
      assert Enum.map(evs, & &1["payload"]) == for({^t, e} <- pairs, do: e["payload"])
    end

    assert [[n]] = raw(s, "SELECT count(*) FROM events WHERE enc = 'z'")
    assert n > 100
    types = raw(s, "SELECT DISTINCT type FROM events WHERE enc = 'z'")
    assert length(types) > 5
  end

  test "background re-encode compresses old plain rows once, segments keep JSON text", %{tmp_dir: dir} do
    s = start(dir)
    {:ok, _} = EventStore.append(s, @topic, [big(), big(), big("session.reported")])
    # rows written before zstd storage are plain text: rewrite the two zstd rows to plain, as an old build stored them
    GenServer.stop(s)
    {:ok, c} = Exqlite.Sqlite3.open(Path.join(dir, "core.db"))

    Polianka.EventStore.Sql.exec!(
      c,
      "UPDATE events SET payload = '#{Jason.encode!(%{"pad" => @pad})}', enc = NULL WHERE enc = 'z'"
    )

    Exqlite.Sqlite3.close(c)
    s = start(dir)
    seg = EventStore.info(s).segments_dir
    assert %{reencoded: 2} = Compaction.run(s, seg)
    assert %{reencoded: 0} = Compaction.run(s, seg)
    assert [[nil], ["z"], ["z"]] = Enum.sort_by(raw(s, "SELECT enc FROM events WHERE topic = '#{@topic}'"), &(&1 || ""))
    {:ok, evs} = Reader.read(s, @topic, 0, 100)
    assert Enum.all?(evs, &(&1["payload"] == %{"pad" => @pad}))

    {:ok, _} = EventStore.export_segments(s)
    rows = seg |> Segments.files() |> Enum.flat_map(&Segments.read_file/1) |> Enum.filter(&(&1["topic"] == @topic))
    assert length(rows) == 3
    assert Enum.all?(rows, &(&1["payload"] == ~s({"pad":"#{@pad}"})))
  end
end
