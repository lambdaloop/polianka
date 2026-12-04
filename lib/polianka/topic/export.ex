defmodule Polianka.Topic.Export do
  @moduledoc """
  Writes each topic of a core.db COPY as its own `topics/<id>/topic.db` (plan B2, `mix topic.export`).

  Rows are copied verbatim with `INSERT .. SELECT` from the attached copy: event rowids, seqs, ids and
  payload bytes stay as they are, entities of the topic come along, and no path is rewritten (run dirs and
  worktrees do not move, failure-audit W8). The transcript entries of the topic's sessions come along too
  (their `topic` column is the session node, not the topic). The topic's projection and ingest checkpoints are
  copied, so the node's first boot resumes from them instead of replaying the whole history; the legacy v1
  checkpoint is left out.
  Blob files the events reference are hardlinked (`Export.Blobs`). The hub's command log is split by topic
  (`Export.Commands`). `export.json` is written last: a topic dir without it is a failed export.

  The live store is refused (`Inventory.check_path/1`): export only a copy taken with `mix polianka.snapshot`.
  """
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Persist.Raw
  alias Polianka.Topic.Export.{Blobs, Commands, Verify}
  alias Polianka.Topic.{Inventory, Store}

  @event_cols Enum.join(Sql.event_cols() ++ ["enc"], ", ")

  @doc """
  Export `copy` to `out`. Options: `topic` (one id, any topic), `topics` (list), default every user topic;
  `blobs_dir` (default `<copy dir>/blobs`), `copy_blobs`, `epoch`, `keep_failed`, `at` (timestamp, tests).
  `{:ok, %{topics: [entry], failed: [id]}}` or `{:error, reason}`; entries are the `export.json` records.
  """
  def run(copy, out, opts \\ []) do
    with :ok <- Inventory.check_path(copy),
         {:ok, src} <- Sqlite3.open(copy, mode: :readonly) do
      try do
        File.mkdir_p!(out)
        ids = topic_ids(src, opts)
        cmds = Commands.load(src)
        results = for id <- ids, do: {id, export_topic(copy, src, cmds, id, out, opts)}
        finish(copy, out, results, opts)
      catch
        kind, e -> {:error, {kind, e}}
      after
        Sqlite3.close(src)
      end
    end
  end

  defp topic_ids(src, opts) do
    cond do
      opts[:topics] ->
        opts[:topics]

      opts[:topic] ->
        [opts[:topic]]

      true ->
        for [t] <- Verify.rows(src, "SELECT DISTINCT topic FROM events ORDER BY topic", []),
            not Inventory.system?(t),
            do: t
    end
  end

  defp finish(copy, out, results, opts) do
    ok = for {_, {:ok, e}} <- results, do: e
    failed = for {id, {:error, why}} <- results, do: %{"topic" => id, "reason" => inspect(why)}

    if failed == [] do
      man = %{
        "schema_version" => Store.schema_version(),
        "exported_from" => Path.expand(copy),
        "epoch" => opts[:epoch],
        "exported_at" => opts[:at] || DateTime.to_iso8601(DateTime.utc_now()),
        "topics" => ok
      }

      Raw.write_atomic!(:export, Path.join(out, "export.json"), JSON.encode!(man))
      {:ok, %{topics: ok, failed: []}}
    else
      {:error, {:topics_failed, failed}}
    end
  end

  # one topic: its dir exists only while it is being written; a failure removes it (unless keep_failed)
  defp export_topic(copy, src, cmds, id, out, opts) do
    dir = Path.join([out, "topics", id])
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    case write_topic(copy, src, cmds, id, dir, opts) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, _} = e ->
        unless opts[:keep_failed], do: File.rm_rf!(dir)
        e
    end
  catch
    kind, e ->
      unless opts[:keep_failed], do: File.rm_rf!(Path.join([out, "topics", id]))
      {:error, {kind, e}}
  end

  defp write_topic(copy, src, cmds, id, dir, opts) do
    path = Path.join(dir, "topic.db")
    {:ok, dst} = Sqlite3.open(path)

    try do
      Enum.each(Sql.schema(), &Sql.exec!(dst, &1))
      Sql.migrate!(dst)

      Sql.exec!(
        dst,
        "CREATE TABLE IF NOT EXISTS command_history (id TEXT PRIMARY KEY, edge TEXT, status TEXT, created_ms INTEGER, acked_at INTEGER, rec TEXT NOT NULL)"
      )

      {:ok, _} = Sql.all(dst, "ATTACH DATABASE ?1 AS src", [copy])
      Sql.exec!(dst, "BEGIN")
      copy_rows(dst, src, id)
      {applied, pending} = Commands.split(cmds, id)
      history(dst, applied)
      Raw.write_atomic!(:export, Path.join(dir, "pending_cmds.json"), JSON.encode!(pending))
      blobs = copy_blobs(dst, src, id, dir, opts)
      sum = Verify.summary(dst, id)
      meta(dst, id, sum, copy, opts)
      Sql.exec!(dst, "COMMIT")

      with :ok <- blobs_ok(blobs) do
        src_sum = Verify.summary(src, id)
        entry(id, src_sum, blobs, applied, pending, sum)
      end
    after
      Sqlite3.close(dst)
    end
  end

  defp copy_rows(dst, src, id) do
    enc = if has_enc?(src), do: "enc", else: "NULL"
    cols = String.replace(@event_cols, "enc", enc)

    Sql.all(
      dst,
      "INSERT INTO main.events (#{@event_cols}) SELECT #{cols} FROM src.events WHERE topic = ?1 ORDER BY seq",
      [id]
    )

    Sql.all(
      dst,
      "INSERT INTO main.entities (kind, id, topic, data, updated_ms) SELECT kind, id, topic, data, updated_ms FROM src.entities WHERE topic = ?1",
      [id]
    )

    # a transcript entry is keyed by its session node: take those of every node that wrote to the topic
    {:ok, _} =
      Sql.all(
        dst,
        "INSERT OR IGNORE INTO main.entities (kind, id, topic, data, updated_ms) SELECT kind, id, topic, data, updated_ms FROM src.entities WHERE kind = 'transcript_entry' AND topic IN (SELECT DISTINCT node FROM src.events WHERE topic = ?1 AND node IS NOT NULL)",
        [id]
      )

    {:ok, _} =
      Sql.all(
        dst,
        "INSERT INTO main.checkpoints SELECT * FROM src.checkpoints WHERE topic IN ('ckpt2:' || ?1, 'ingest:' || ?1, 'unmerged:' || ?1)",
        [id]
      )
  end

  defp has_enc?(src), do: ["enc"] in Verify.rows(src, "SELECT name FROM pragma_table_info('events')", [])

  defp history(dst, applied) do
    for r <- applied do
      Sql.all(
        dst,
        "INSERT OR REPLACE INTO command_history (id, edge, status, created_ms, acked_at, rec) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        [r["id"], r["edge"], r["status"], r["created_ms"], r["acked_at"], JSON.encode!(r)]
      )
    end
  end

  # blobs the topic's events name, limited to those with an index row; names without a row are counted, not copied
  defp copy_blobs(dst, src, id, dir, opts) do
    src_dir = opts[:blobs_dir] || default_blobs(src)
    named = named_blobs(src, id)
    have = Enum.filter(named, &(Verify.rows(src, "SELECT sha256 FROM blobs WHERE sha256 = ?1", [&1]) != []))

    results =
      for sha <- have do
        Sql.all(
          dst,
          "INSERT OR IGNORE INTO main.blobs (sha256, bytes, stored_bytes, mime, origin, created_at) SELECT sha256, bytes, stored_bytes, mime, origin, created_at FROM src.blobs WHERE sha256 = ?1",
          [sha]
        )

        {sha, Blobs.put(src_dir, Path.join(dir, "blobs"), sha, copy: opts[:copy_blobs])}
      end

    %{
      named: length(named),
      indexed: length(have),
      unresolved: length(named) - length(have),
      errors: for({sha, {:error, why}} <- results, do: {sha, why})
    }
  end

  defp default_blobs(src) do
    [[_, _, file]] = Verify.rows(src, "PRAGMA database_list", []) |> Enum.take(1)
    Path.join(Path.dirname(file), "blobs")
  end

  defp named_blobs(src, id), do: named_blobs(src, id, 0, MapSet.new())

  defp named_blobs(src, id, after_seq, acc) do
    case Verify.rows(src, "SELECT seq, payload FROM events WHERE topic = ?1 AND seq > ?2 ORDER BY seq LIMIT 2000", [
           id,
           after_seq
         ]) do
      [] ->
        acc |> MapSet.to_list() |> Enum.sort()

      rows ->
        acc =
          Enum.reduce(rows, acc, fn [_, p], a ->
            p |> Reader.payload() |> Blobs.refs() |> Enum.reduce(a, &MapSet.put(&2, &1))
          end)

        named_blobs(src, id, rows |> List.last() |> hd(), acc)
    end
  end

  defp blobs_ok(%{errors: []}), do: :ok
  defp blobs_ok(%{errors: errors}), do: {:error, {:blobs, Enum.take(errors, 5)}}

  defp meta(dst, id, sum, copy, opts) do
    for {k, v} <- [
          {"schema_version", Integer.to_string(Store.schema_version())},
          {"topic_id", id},
          {"head_seq", Integer.to_string(sum["head_seq"])},
          {"exported_from", Path.expand(copy)},
          {"epoch", to_string(opts[:epoch] || "")},
          {"exported_at", opts[:at] || DateTime.to_iso8601(DateTime.utc_now())}
        ] do
      Sql.all(dst, "INSERT OR REPLACE INTO meta (k, v) VALUES (?1, ?2)", [k, v])
    end
  end

  defp entry(id, src_sum, blobs, applied, pending, dst_sum) do
    cond do
      dst_sum["digest"] != src_sum["digest"] ->
        {:error, {:digest_mismatch, id}}

      dst_sum["events"] != src_sum["events"] ->
        {:error, {:event_count_mismatch, id}}

      true ->
        {:ok,
         Map.merge(src_sum, %{
           "topic" => id,
           "blobs" => %{"named" => blobs.named, "copied" => blobs.indexed, "unresolved" => blobs.unresolved},
           "commands" => %{"applied" => length(applied), "pending" => length(pending)}
         })}
    end
  end
end
