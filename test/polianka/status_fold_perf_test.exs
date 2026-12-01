defmodule Polianka.StatusFoldPerfTest do
  # A live session.status on a topic with thousands of sessions paid a full rollup (every session, an inbox scan per
  # session) and a sessions-table scan for the deleted tombstones on the Topic.Server: ~60ms per status event here.
  # Now one open-inbox read, a projected sessions select and no tombstone scan: ~10ms. The bound below is loose for a
  # loaded machine and still fails the old path.
  use ExUnit.Case, async: false
  alias Polianka.{Parity, Projection}
  alias Polianka.Projection.Changes
  alias Polianka.Topic.{Tables, TableSync}

  @n 3000

  setup do
    if Process.whereis(Tables) == nil, do: start_supervised!(Tables)
    topic = "t_fold_perf_#{System.unique_integer([:positive])}"
    on_exit(fn -> if Process.whereis(Tables), do: Tables.drop(topic) end)
    {:ok, topic: topic}
  end

  defp ev(i, node, type, payload) do
    ts = "2026-01-01T00:00:00.#{String.pad_leading(Integer.to_string(i), 6, "0")}Z"

    %{
      "id" => "e_fp_#{i}",
      "node" => node,
      "gen" => "g1",
      "ts" => ts,
      "received_at" => ts,
      "type" => type,
      "v" => 2,
      "payload" => payload
    }
  end

  defp sid(i), do: "s_fp#{i}"

  # thousands of sessions in a tree under the parity root, open asks on some, a few deleted and archived
  defp big_stream do
    a = Parity.topic_a()
    base = Parity.events(:small) |> Parity.only(a) |> Enum.map(&elem(&1, 1))
    renumber(base ++ spawns() ++ asks() ++ marks(), a)
  end

  defp spawns do
    for i <- 1..@n do
      parent = if i <= 10, do: "s_par_root", else: sid(div(i, 10))
      st = Enum.at(["idle", "running", "working", "complete"], rem(i, 4))

      ev(1000 + i, sid(i), "session.spawned", %{
        "session" => %{"id" => sid(i), "name" => "n#{i}", "parent" => parent, "status" => st, "cost_usd" => i / 100}
      })
    end
  end

  defp asks do
    for i <- 1..@n, rem(i, 37) == 0 do
      payload = %{"id" => "a_fp#{i}", "node" => sid(i), "takeaway" => "ask #{i}", "body" => "?", "status" => "open"}
      ev(10_000 + i, sid(i), "ask.created", Map.put(payload, "options", ["A", "B"]))
    end
  end

  defp marks do
    deletes = for i <- 1..@n, rem(i, 211) == 0, do: ev(20_000 + i, sid(i), "session.deleted", %{"node" => sid(i)})
    archives = for i <- 1..@n, rem(i, 307) == 0, do: ev(30_000 + i, sid(i), "session.archived", %{"node" => sid(i)})
    deletes ++ archives
  end

  defp renumber(events, a) do
    events
    |> Enum.with_index(1)
    |> Enum.map(fn {e, i} -> e |> Map.put("topic", a) |> Map.put("seq", i) |> Map.put("rowid", i) end)
  end

  defp statuses(from) do
    for j <- 1..40 do
      # a deleted one among them: keep_deleted must still drop the row the status re-created
      i = if j == 7, do: 211, else: 1 + rem(j * 397, @n)
      st = Enum.at(["idle", "running", "waiting_ask", "working", "error"], rem(j, 5))

      ev(40_000 + j, sid(i), "session.status", %{"node" => sid(i), "status" => st, "cost_usd" => j / 10})
      |> Map.put("topic", Parity.topic_a())
      |> Map.put("seq", from + j)
      |> Map.put("rowid", from + j)
    end
  end

  test "a session.status fold on a topic with thousands of sessions is fast and equals the full finalize",
       %{topic: topic} do
    events = big_stream()
    map = Enum.reduce(events, Projection.new(), &Projection.apply(&2, &1))
    seq = length(events)
    tid = Tables.rebuild(topic, Changes.snapshot(map), seq)
    store = %{Projection.new_store(tid) | aux: Projection.finalize(map).aux}

    {store, map, times} =
      Enum.reduce(statuses(seq), {store, map, []}, fn ev, {sp, mp, ts} ->
        {us, sp} =
          :timer.tc(fn -> TableSync.fold(%{topic: topic, proj_mod: Projection, proj: sp, seq: ev["seq"] - 1}, ev) end)

        for t <- ~w(sessions topics topic_ingest),
            do: assert(TableSync.parity(sp, t) == :ok, "#{t} after #{ev["node"]}")

        {sp, Projection.apply(mp, ev), [us | ts]}
      end)

    for t <- Projection.tables() do
      assert {:ok, rows} = Tables.rows(topic, t)
      assert rows == Projection.rows(map, t), "table #{t} differs from the map fold"
    end

    assert Tables.row(topic, "sessions", sid(211)) == {:ok, nil}
    assert store.tables.ov == %{}

    median = times |> Enum.sort() |> Enum.at(div(length(times), 2))
    IO.puts("status fold over #{@n} sessions: median #{median}us, max #{Enum.max(times)}us")
    assert median < 25_000, "median status fold #{median}us"
  end
end
