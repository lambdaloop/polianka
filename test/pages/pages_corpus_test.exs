defmodule Polianka.PagesCorpusTest do
  @moduledoc """
  Gate 3 for lane L at volume: 1000 Quint traces of `quint/recs.qnt` (500 of `gen/proposed__base.qnt`, 500 of
  `gen/proposed__hub_gone.qnt`, see the corpus `#meta`) replayed against the view tables and the page cursor with
  the mapping of `Polianka.PagesReplayTest` (state diff, answers.md Q5). The corpus keeps per state only what the
  mapping reads: `[cacheOk, shownN, rows appended to log]`.

  Every step: the rows the page shows equal the model's `shownN` and never exceed what the store has
  (DisplayNoHole); at the end the page shows every row (DisplayCurrent).
  """
  use ExUnit.Case, async: true

  alias Polianka.EventStore.Sql
  alias Polianka.Pages.{PageCursor, Views}
  alias Polianka.Records.Switch

  @corpus Path.expand("fixtures/corpus_1000.json.gz", __DIR__)
  @external_resource @corpus

  test "1000 traces (base and hub_gone) replay with no hole and a current page at the end" do
    %{"traces" => traces} = @corpus |> File.read!() |> :zlib.gunzip() |> JSON.decode!()
    assert length(traces) == 1000
    assert Enum.count(traces, &String.starts_with?(&1["name"], "hub_gone")) == 500

    drained =
      for %{"name" => name, "states" => states} <- traces do
        st = store()
        {:ok, _} = Switch.set(st, "lili", "page", "t1", "new")

        final =
          states
          |> Enum.chunk_every(2, 1, :discard)
          |> Enum.with_index(1)
          |> Enum.reduce(%{cursor: nil, shown: 0, lost: false, rows: 0}, fn {[a, b], i}, p ->
            p = step(st, p, a, b)
            [_, shown_n, _] = b
            assert p.shown == shown_n, "#{name} step #{i}: page shows #{p.shown}, model #{shown_n}"
            assert p.shown <= written(st), "#{name} step #{i}: hole"
            p
          end)

        # DisplayCurrent where the model drained (its last state shows its whole log)
        [_, last_shown, _] = List.last(states)
        if last_shown == final.rows, do: assert(final.shown == written(st), "#{name}: page not current at the end")
        close(st)
        last_shown == final.rows
      end

    # a real share of the traces end drained, so the end check is exercised
    assert Enum.count(drained, & &1) > 100
  end

  defp step(st, p, [ok_a, shown_a, _], [ok_b, shown_b, new]) do
    p = Enum.reduce(new, p, fn [k, id], p -> put(st, k, id, p) end)
    p = if ok_a == 1 and ok_b == 0, do: %{p | cursor: nil, lost: true}, else: p
    if shown_b > shown_a, do: show(st, p, shown_b - shown_a, shown_b), else: p
  end

  # a lost page rebuilds from the store: a cursor from 0, up to the rows the model shows
  defp show(st, %{cursor: nil, lost: true} = p, _d, target),
    do: pull(%{p | cursor: from_zero(st), shown: 0, lost: false}, target)

  defp show(st, %{cursor: nil} = p, d, _target), do: pull(%{p | cursor: from_zero(st)}, d)
  defp show(_st, p, d, _target), do: pull(p, d)

  defp from_zero(st), do: %{PageCursor.start(st, "t1", "n1") | cursor: 0}

  defp pull(%{cursor: c} = p, d) do
    case PageCursor.pull(c, limit: d) do
      {:changed, c, changes} -> %{p | cursor: c, shown: p.shown + length(changes)}
      {:same, c} -> %{p | cursor: c}
    end
  end

  defp store do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)
    {:conn, db}
  end

  defp close({:conn, db}), do: Exqlite.Sqlite3.close(db)

  defp written(st) do
    {:ok, rows} = Views.page(st, "n1", nil, 10_000)
    length(rows)
  end

  defp put({:conn, db}, k, id, p) do
    i = p.rows
    eid = "#{k}-#{id}-#{i}"
    data = JSON.encode!(%{"entry_id" => eid, "node" => "n1", "kind" => k, "ord" => i})

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('transcript_entry', ?1, 'n1', ?2, 0)",
        ["n1/" <> eid, data]
      )

    %{p | rows: i + 1}
  end
end
