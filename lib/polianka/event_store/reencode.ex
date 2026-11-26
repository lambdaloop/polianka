defmodule Polianka.EventStore.Reencode do
  @moduledoc """
  Background re-encode of old rows to `enc = 'z'` (spec 22, `:payload_zstd`). `plan/3` lists plain rows
  over 1 KB on a read connection, `apply/2` runs in the writer and compresses them, one batch per
  writer request (`@batch` rows). Rows of topics where the flag is off, and types some SQL reads as
  text (`Insert.plain_types/0`), are left alone. A row is only rewritten while `enc IS NULL`, so a
  repeat run is a no-op.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.{Insert, Sql}

  @batch 2_000
  @min 1024

  def batch, do: @batch

  @doc "`{:ok, [rowid]}` of rows after `after_rowid` that should be compressed, at most `@batch` scanned."
  def plan(read, after_rowid) do
    sql =
      "SELECT rowid, topic, type FROM events WHERE rowid > ?1 AND enc IS NULL AND length(payload) > ?2 ORDER BY rowid LIMIT ?3"

    with {:ok, rows} <- read.(sql, [after_rowid, @min, @batch]) do
      ids =
        for [id, topic, type] <- rows,
            type not in Insert.plain_types(),
            Polianka.Flags.on?(topic, :payload_zstd),
            do: id

      {:ok, ids, rows |> List.last() |> then(&(&1 && hd(&1)))}
    end
  end

  @doc "Writer side: compress `rowids` that are still plain text. `{:ok, n}`."
  def apply(db, rowids) do
    marks = Enum.map_join(1..max(length(rowids), 1), ",", &"?#{&1}")

    with {:ok, rows} <-
           Sql.all(db, "SELECT rowid, payload FROM events WHERE enc IS NULL AND rowid IN (#{marks})", rowids) do
      Enum.reduce_while(rows, {:ok, 0}, fn [id, text], {:ok, n} ->
        case Sql.all(db, "UPDATE events SET payload = ?1, enc = 'z' WHERE rowid = ?2", [
               {:blob, EventStore.zstd(text)},
               id
             ]) do
          {:ok, _} -> {:cont, {:ok, n + 1}}
          e -> {:halt, e}
        end
      end)
    end
  end
end
