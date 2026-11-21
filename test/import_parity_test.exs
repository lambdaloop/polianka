defmodule Polianka.ImportParityTest do
  @moduledoc """
  Reduce every event of the hub.db copy (rowid order, upcast) through `Polianka.Projection` and compare every
  projected table with the reference, column by column. Mismatch classes are printed with counts.

  Reference: `POLIANKA_PARITY_DB`, else `var/import/hub.rebuilt.db` (the copy replayed by the current Python
  reducers, see test/projection/rebuild_ref.py), else the raw copy `var/import/hub.db`. The raw copy carries rows
  written by older hub versions (e.g. key-result items and drift flags under settings since turned off), so only
  the rebuilt reference is expected to reach parity.

  Run: `pixi run mix test test/import_parity_test.exs --include slow`
  """
  use ExUnit.Case, async: false
  alias Exqlite.Sqlite3
  alias Polianka.Projection
  alias Polianka.Projection.{Db, Schema}

  @moduletag :slow
  @moduletag timeout: 900_000

  @copy "var/import/hub.db"
  @rebuilt "var/import/hub.rebuilt.db"

  # tables not produced by event reducers: live command queue, transcript mirror (L1a kind), human-only input
  @skip ~w(commands transcript_entries grill_drafts report_seen report_metrics feedback claims)
  # volatile: Python stamps the max ext received_at, re-derived at rebuild time
  @volatile %{"topic_ingest" => ["last_event_at"]}

  # {table, column, reason}: columns where the Elixir side differs on purpose
  @allow [
    {"ui_dialogs", "method", "upcast: legacy dialog method custom -> input (orig_method kept)"},
    {"ui_dialogs", "payload", "upcast: payload carries method input + orig_method"},
    {"inbox_items", "subkind", "upcast: dialog:custom -> dialog:input"},
    {"attachments", "kind", "upcast: result.created attachment kind text -> file"},
    {"ledger_entries", "links", "upcast: link kind ref -> file (orig_kind kept)"},
    {"sessions", "attention", "hub counts minus inbox_human_state dismissals (human UI state, not events)"},
    {"topics", "attention", "hub counts minus inbox_human_state dismissals (human UI state, not events)"}
  ]

  setup_all do
    ref = System.get_env("POLIANKA_PARITY_DB") || Enum.find([@rebuilt, @copy], &File.exists?/1)

    if ref && File.exists?(@copy) do
      {:ok, ref: Path.expand(ref)}
    else
      {:ok, ref: nil}
    end
  end

  test "projection rows equal the reference tables", %{ref: ref} do
    if ref == nil do
      IO.puts("skip: no #{@copy}")
    else
      {:ok, src} = Sqlite3.open(Path.expand(@copy), mode: :readonly)
      {:ok, db} = Sqlite3.open(ref, mode: :readonly)

      st =
        src
        |> query("SELECT rowid AS rowid, * FROM events ORDER BY rowid")
        |> Enum.reduce(Projection.new(), fn e, st ->
          Projection.apply(st, Map.update!(e, "payload", &if(&1, do: JSON.decode!(&1), else: %{})))
        end)

      assert st.errors == [], "reducer errors: #{inspect(Enum.take(st.errors, 5))}"
      st = Projection.finalize(st)
      allowed = MapSet.new(@allow, fn {t, c, _} -> {t, c} end)

      report =
        for t <- Schema.tables(), t not in @skip, ref_rows = try_query(db, t), ref_rows != nil do
          compare(t, ref_rows, Db.all(st, t), allowed)
        end

      for {t, n, classes} <- report, classes != %{} do
        IO.puts("#{t} (#{n} rows): #{inspect(classes)}")
      end

      for {t, c, why} <- @allow, do: IO.puts("allowed #{t}.#{c}: #{why}")
      bad = for {t, _, classes} <- report, {cls, n} <- classes, not allowed?(t, cls, allowed), do: {t, cls, n}
      assert bad == [], "mismatches: #{inspect(bad)}"
    end
  end

  defp allowed?(t, {:col, c}, allowed), do: MapSet.member?(allowed, {t, c})
  defp allowed?(_, _, _), do: false

  defp compare(t, ref_rows, ex_rows, _allowed) do
    pk = Schema.pk(t)
    cols = Schema.cols(t) -- Map.get(@volatile, t, [])
    key = fn r -> if pk == [], do: Enum.map(cols, &norm(r[&1])), else: Enum.map(pk, &norm(r[&1])) end
    pm = Map.new(ref_rows, &{key.(&1), &1})
    em = Map.new(ex_rows, &{key.(&1), &1})
    only_ref = length(Map.keys(pm) -- Map.keys(em))
    only_ex = length(Map.keys(em) -- Map.keys(pm))

    diffs =
      for {k, pr} <- pm, er = em[k], er != nil, c <- cols, norm(pr[c]) != norm(er[c]) do
        {:col, c}
      end
      |> Enum.frequencies()

    classes =
      diffs
      |> then(&if(only_ref > 0, do: Map.put(&1, :only_ref, only_ref), else: &1))
      |> then(&if(only_ex > 0, do: Map.put(&1, :only_ex, only_ex), else: &1))

    {t, length(ref_rows), classes}
  end

  # SQLite stores JSON as text, bools as 0/1, and TEXT affinity turns numbers into strings
  defp norm(v) when is_binary(v) do
    cond do
      String.starts_with?(v, ["{", "["]) ->
        case JSON.decode(v) do
          {:ok, d} -> norm(d)
          _ -> v
        end

      Regex.match?(~r/^-?\d+(\.\d+)?$/, v) ->
        {f, _} = Float.parse(v)
        Float.round(f, 4)

      true ->
        v
    end
  end

  defp norm(true), do: 1.0
  defp norm(false), do: 0.0
  defp norm(v) when is_float(v), do: Float.round(v, 4)
  defp norm(v) when is_integer(v), do: Float.round(v * 1.0, 4)
  defp norm(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, norm(x)} end)
  defp norm(v) when is_list(v), do: Enum.map(v, &norm/1)
  defp norm(v), do: v

  defp try_query(db, t) do
    query(db, "SELECT * FROM #{t}")
  rescue
    _ -> nil
  end

  defp query(db, sql) do
    {:ok, s} = Sqlite3.prepare(db, sql)
    {:ok, cols} = Sqlite3.columns(db, s)
    {:ok, rows} = Sqlite3.fetch_all(db, s)
    Enum.map(rows, &Map.new(Enum.zip(cols, &1)))
  end
end
