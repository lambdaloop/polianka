defmodule Polianka.Test.MonitorsFx do
  @moduledoc "Record builders and a raw-row insert for the lane I monitor tests."
  alias Polianka.Records.Record

  @base [topic: "t1", owner: "node:t1"]

  def w(kind, id, f \\ []),
    do: struct(Record, [kind: kind, id: id, half: "wanted", writer: "hub", version: 1, state: "active"] ++ @base ++ f)

  def s(kind, id, f \\ []) do
    fields = [kind: kind, id: id, half: "seen", writer: "node:t1", seen_version: 1, state: "ok", reason: "applied"]
    struct(Record, fields ++ @base ++ f)
  end

  def q(kind, id, f \\ []),
    do:
      struct(
        Record,
        [kind: kind, id: id, half: "request", topic: "t1", owner: "session:a", writer: "hub", state: "new"] ++ f
      )

  @doc "Insert `r` as a raw row, bypassing the store's rules (a broken record the monitors must catch)."
  def raw!(db, r) do
    cols = Record.cols()
    ph = Enum.map_join(1..length(cols), ",", &"?#{&1}")
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, "INSERT OR REPLACE INTO records (#{Enum.join(cols, ",")}) VALUES (#{ph})")
    :ok = Exqlite.Sqlite3.bind(stmt, Record.to_row(r))
    {:ok, _} = Exqlite.Sqlite3.fetch_all(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
  end
end
