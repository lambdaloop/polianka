defmodule Polianka.EventStore.Compact do
  @moduledoc """
  Storage compaction of superseded events (spec 22). A row of a type in `Protocol.Supersedes` is deleted
  only when all three hold:

    1. it is exported: its rowid is within `meta.segment_last_rowid` and covered by segment files,
    2. its seq is below the topic's checkpoint seq (the newer of the legacy key and the `ckpt2:` key),
    3. a newer row of the same (topic, node, type) exists.

  `plan/3` finds candidates on a read connection. `delete/2` runs in the writer and re-checks all three
  guards in SQL, so a stale plan can never delete a row that stopped qualifying.
  """
  alias Polianka.EventStore.{Segments, Sql}
  alias Polianka.Protocol.Supersedes

  @batch 500

  defp guards(t) do
    """
    #{t}.type IN (#{Enum.map_join(Supersedes.types(), ",", &"'#{&1}'")})
    AND #{t}.rowid <= (SELECT CAST(v AS INTEGER) FROM meta WHERE k = 'segment_last_rowid')
    AND #{t}.seq < (SELECT MAX(c.seq) FROM checkpoints c WHERE c.topic IN (#{t}.topic, 'ckpt2:' || #{t}.topic))
    AND EXISTS (SELECT 1 FROM events n WHERE n.topic = #{t}.topic AND n.node IS #{t}.node
                AND n.type = #{t}.type AND n.rowid > #{t}.rowid)
    """
  end

  @doc "Highest rowid such that every rowid from the first segment file up to it is in a segment file."
  def covered(dir) do
    infos = if File.dir?(dir), do: Segments.infos(dir), else: []

    infos
    |> Enum.sort_by(&{&1.first, -&1.last})
    |> Enum.reduce_while(nil, fn i, acc ->
      cond do
        acc == nil -> {:cont, i.last}
        i.first <= acc + 1 -> {:cont, max(acc, i.last)}
        true -> {:halt, acc}
      end
    end)
  end

  @doc """
  Candidate rowids after `after_rowid`, at most `limit`. `read` is `fn sql, params -> {:ok, rows} | {:error, e} end`,
  `covered` the rowid up to which segment files cover the record (`covered/1`).
  """
  def plan(read, covered, after_rowid \\ 0, limit \\ @batch) do
    sql =
      "SELECT e.rowid FROM events e WHERE e.rowid > ?1 AND e.rowid <= ?2 AND #{guards("e")} ORDER BY e.rowid LIMIT ?3"

    case covered && read.(sql, [after_rowid, covered, limit]) do
      {:ok, rows} -> {:ok, Enum.map(rows, &hd/1)}
      nil -> {:ok, []}
      e -> e
    end
  end

  @doc "Writer side: delete the rows of `rowids` that still pass every guard. `{:ok, deleted}`."
  def delete(db, rowids) when rowids != [] do
    marks = Enum.map_join(1..length(rowids), ",", &"?#{&1}")

    with {:ok, _} <- Sql.all(db, "DELETE FROM events WHERE rowid IN (#{marks}) AND #{guards("events")}", rowids) do
      Sql.one(db, "SELECT changes()")
    end
  end

  def delete(_db, []), do: {:ok, 0}
end
