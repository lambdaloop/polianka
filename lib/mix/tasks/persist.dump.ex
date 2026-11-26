defmodule Mix.Tasks.Persist.Dump do
  @shortdoc "Print one Persist kind from edge_state.db as JSON"
  @moduledoc """
  `mix persist.dump <kind> [db_path]`: prints `{key => decoded body}` for every row of the kind. Opens the db
  read-through a copy, so run it on a copy of `edge_state.db`, never the live node's file.
  """
  use Mix.Task
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql

  @impl Mix.Task
  def run([kind, path]) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    {:ok, rows} = Sql.all(db, "SELECT key, body FROM k_#{String.replace(kind, ~r/[^a-z_]/, "")} ORDER BY key")
    Sqlite3.close(db)
    out = for [k, b] <- rows, into: %{}, do: {k, JSON.decode!(b)}
    Mix.shell().info(JSON.encode!(out))
  end

  def run(_), do: Mix.raise("usage: mix persist.dump <kind> <path to a copy of edge_state.db>")
end
