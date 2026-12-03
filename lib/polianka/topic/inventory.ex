defmodule Polianka.Topic.Inventory do
  @moduledoc """
  What the architecture migration has to move, counted from a COPY of core.db (architecture B0, `mix topic.inventory`).

  Per topic: event count, head seq, first and last event time, payload bytes, the most frequent event types,
  entity rows by kind, the checkpoint seq. Totals: topics, events, blobs. The numbers size the export (B2), the
  window (B6) and the rehearsal (B7).

  The file is opened `mode: :readonly` and the live store is refused: `check_path/1` rejects `$POLIANKA_DATA/core.db`
  (never open the live core.db from outside: a reader can block the hub's writer). Take a copy with
  `mix polianka.snapshot DEST`, which runs inside the node.
  """
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql

  @top_types 5

  @doc "Inventory of the core.db copy at `path`: `{:ok, map}` or `{:error, reason}`."
  @spec collect(Path.t()) :: {:ok, map} | {:error, term}
  def collect(path) do
    with :ok <- check_path(path),
         {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        {:ok, read(db)}
      catch
        kind, e -> {:error, {kind, e}}
      after
        Sqlite3.close(db)
      end
    end
  end

  @doc """
  `:ok` when `path` is a file that is not the live store. The live store is `$POLIANKA_DATA/core.db` (resolved,
  so a symlink to it is refused too).
  """
  @spec check_path(Path.t()) :: :ok | {:error, term}
  def check_path(path) do
    live = System.get_env("POLIANKA_DATA") |> live_core()

    cond do
      not File.regular?(path) -> {:error, {:not_a_file, path}}
      live != nil and real(path) == real(live) -> {:error, {:live_store, path}}
      true -> :ok
    end
  end

  defp live_core(nil), do: nil
  defp live_core(dir), do: Path.join(dir, "core.db")

  defp real(p), do: p |> Path.expand() |> resolve()

  defp resolve(p) do
    case File.read_link(p) do
      {:ok, t} -> t |> Path.expand(Path.dirname(p)) |> resolve()
      _ -> p
    end
  end

  @topic_sql "SELECT topic, count(*), max(seq), min(ts), max(ts), sum(length(payload)) FROM events GROUP BY topic ORDER BY topic"

  defp topic_row([t, n, head, first, last, bytes], types, ents, ckpt) do
    %{
      "topic" => t,
      "events" => n,
      "head_seq" => head,
      "first_ts" => first,
      "last_ts" => last,
      "payload_bytes" => bytes,
      "top_types" => top_types(types, t),
      "entities" => for([^t, k, c] <- ents, into: %{}, do: {k, c}),
      "checkpoint_seq" => ckpt[t]
    }
  end

  defp read(db) do
    types = rows(db, "SELECT topic, type, count(*) FROM events GROUP BY topic, type")
    ents = rows(db, "SELECT topic, kind, count(*) FROM entities GROUP BY topic, kind")
    ckpt = Map.new(rows(db, "SELECT topic, seq FROM checkpoints"), fn [t, s] -> {t, s} end)

    topics =
      for row <- rows(db, @topic_sql), do: topic_row(row, types, ents, ckpt)

    [[blob_n, blob_bytes]] = rows(db, "SELECT count(*), coalesce(sum(bytes), 0) FROM blobs")
    topics_ = Enum.map(topics, & &1["topic"])

    %{
      "topics" => topics,
      "totals" => %{
        "topics" => length(topics),
        "user_topics" => Enum.count(topics_, &(not system?(&1))),
        "events" => topics |> Enum.map(& &1["events"]) |> Enum.sum(),
        "blobs" => blob_n,
        "blob_bytes" => blob_bytes
      }
    }
  end

  @doc "System topics (`_flags`, `_cmd:<edge>`, ...) start with an underscore: they are not user topics."
  def system?(topic), do: String.starts_with?(topic, "_")

  defp top_types(types, t) do
    for([^t, type, c] <- types, do: {type, c})
    |> Enum.sort_by(fn {type, c} -> {-c, type} end)
    |> Enum.take(@top_types)
    |> Enum.map(fn {type, c} -> %{"type" => type, "count" => c} end)
  end

  defp rows(db, sql) do
    case Sql.all(db, sql, []) do
      {:ok, r} -> r
      {:error, e} -> throw({:sql, sql, e})
    end
  end

  @doc "One line per topic, then the totals, for a terminal."
  @spec render(map) :: String.t()
  def render(%{"topics" => topics, "totals" => tot}) do
    lines =
      for t <- topics do
        "#{pad(t["topic"], 30)} events=#{pad(t["events"], 8)} head=#{pad(t["head_seq"], 8)} bytes=#{pad(t["payload_bytes"], 10)} last=#{t["last_ts"]}"
      end

    Enum.join(lines ++ ["", "totals: " <> JSON.encode!(tot)], "\n")
  end

  defp pad(v, n), do: v |> to_string() |> String.pad_trailing(n)
end
