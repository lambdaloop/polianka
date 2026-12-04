defmodule Polianka.TopicNode.HubSessions do
  @moduledoc """
  The hub-era session state of a topic node's sessions (`k_session_state` of the hub's `edge_state.db`: the
  jcode session id, harness epoch and seq, turns, cost).

  A topic moved by the migration window got its event log and runtime rows, but its sessions' state rows stayed
  in the hub's `edge_state.db`, so the node's first boot found no row and started a fresh jcode session in place
  of the hub-era one (universal-fish, 12-04: the manager's 3 MB history looked empty). Two paths now carry it:

    * the export writes the topic's rows into the staged topic dir's `edge_state.db` (`seed/3`);
    * a topic node whose own store has no row for a session reads the hub's file (`import/1`), for topics moved
      before this existed.

  The hub's file is read without a lock (`immutable=1`, or a private copy when its WAL holds frames), each read
  short-lived and closed: a topic node never holds a connection to the hub's store.
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql
  alias Polianka.Persist.Raw

  @table "k_session_state"

  @doc "The hub's `edge_state.db` as this node sees it: `:test_hub_state_db`, else `<topics_dir>/../edge_state.db` on a topic node, else nil."
  def hub_db do
    case Polianka.Config.get(:test_hub_state_db) do
      p when is_binary(p) ->
        p

      _ ->
        cfg = Polianka.Config.get(:topic_node) || []
        if cfg[:id] && cfg[:topics_dir], do: Path.join(Path.dirname(cfg[:topics_dir]), "edge_state.db")
    end
  end

  @doc """
  The state of session `sid` saved at `key` (an absolute `polianka-session.<sid>.json` path), from the node's
  own store, else the hub's: the decoded map, imported into the node's store under `key`, or nil.
  """
  def import(sid, key, db \\ hub_db()) do
    with %{} = row <- find(sid, key, db),
         {:ok, %{} = m} <- JSON.decode(row.body),
         :ok <- Polianka.Persist.put_bytes(:session_state, key, row.body) do
      Logger.warning(
        "session #{sid}: no state row on this node, imported the hub-era one (jcode #{m["jsid"]}) from #{db}"
      )

      m
    else
      _ -> nil
    end
  end

  @doc "Is `jsid` the hub-era jcode session of `sid` (so it must never be swapped for a fresh one)?"
  def hub_era?(sid, key, jsid, db \\ hub_db()) do
    is_binary(jsid) and
      case find(sid, key, db) do
        %{body: body} -> match?({:ok, %{"jsid" => ^jsid}}, JSON.decode(body))
        _ -> false
      end
  end

  @doc "The hub row of `sid` (`%{key, v, body, updated_ms}`), the one at `key` first, else its newest; nil when none."
  def find(_sid, _key, nil), do: nil

  def find(sid, key, db) do
    case rows(db, [sid]) do
      {:ok, []} -> nil
      {:ok, rows} -> Enum.find(rows, &(&1.key == key)) || Enum.max_by(rows, & &1.updated_ms)
      {:error, _} -> nil
    end
  end

  @doc """
  Every `k_session_state` row of `db` that belongs to one of `sids` (key `.../polianka-session.<sid>.json` and a
  body naming that id, or none). `{:ok, rows}`; a missing file or table is `{:ok, []}`.
  """
  def rows(db, sids) do
    if File.regular?(db) do
      # the hub writes while we read without a lock: a torn page reads as an error, a second read is clean
      with {:error, _} <- read(db, MapSet.new(sids)), do: read(db, MapSet.new(sids))
    else
      {:ok, []}
    end
  end

  @doc "Write `rows` into the `k_session_state` table of the `edge_state.db` in `dir` (the staged topic dir). `{:ok, n}`."
  def seed(rows, dir) do
    {:ok, db} = Sqlite3.open(Path.join(dir, "edge_state.db"))

    try do
      Sql.exec!(db, create_sql())
      Sql.exec!(db, "BEGIN IMMEDIATE")

      for r <- rows do
        {:ok, _} =
          Sql.all(db, "INSERT OR REPLACE INTO #{@table}(key, v, body, updated_ms) VALUES (?1, ?2, ?3, ?4)", [
            r.key,
            r.v,
            {:blob, r.body},
            r.updated_ms
          ])
      end

      Sql.exec!(db, "COMMIT")
      {:ok, length(rows)}
    after
      Sqlite3.close(db)
    end
  end

  defp create_sql,
    do:
      "CREATE TABLE IF NOT EXISTS #{@table} (key TEXT PRIMARY KEY, v INTEGER NOT NULL, body BLOB NOT NULL, updated_ms INTEGER NOT NULL)"

  # a WAL with frames in it holds rows the main file lacks: read a private copy (the copy replays it), else the
  # file itself with immutable=1 (no lock, so the hub's exclusive handle is never in the way)
  defp read(db, sids) do
    wal = db <> "-wal"

    if match?({:ok, %{size: n}} when n > 0, File.stat(wal)) do
      tmp = Path.join(System.tmp_dir!(), "hub-sessions-#{System.unique_integer([:positive])}")

      try do
        File.mkdir_p!(tmp)
        copy = Path.join(tmp, "edge_state.db")
        Raw.copy!(:scratch, db, copy)
        Raw.copy!(:scratch, wal, copy <> "-wal")
        query(copy, [], sids)
      after
        File.rm_rf(tmp)
      end
    else
      query(uri(db), [mode: :readonly], sids)
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp query(path, open_opts, sids) do
    case Sqlite3.open(path, open_opts) do
      {:ok, conn} ->
        try do
          case Sql.all(conn, "SELECT key, v, body, updated_ms FROM #{@table}") do
            {:ok, rows} ->
              {:ok, for([k, v, b, u] <- rows, mine?(k, b, sids), do: %{key: k, v: v, body: b, updated_ms: u})}

            {:error, e} ->
              if(to_string(e) =~ "no such table", do: {:ok, []}, else: {:error, e})
          end
        after
          Sqlite3.close(conn)
        end

      {:error, e} ->
        {:error, e}
    end
  end

  defp mine?(key, body, sids) do
    with "polianka-session." <> rest <- Path.basename(key),
         sid = String.replace_suffix(rest, ".json", ""),
         true <- MapSet.member?(sids, sid) do
      case JSON.decode(body) do
        {:ok, %{"id" => id}} -> id == sid
        {:ok, %{}} -> true
        _ -> false
      end
    else
      _ -> false
    end
  end

  defp uri(path) do
    esc = path |> String.replace("%", "%25") |> String.replace("?", "%3f") |> String.replace("#", "%23")
    "file:#{esc}?immutable=1"
  end
end
