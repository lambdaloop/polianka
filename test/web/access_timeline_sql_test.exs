defmodule PoliankaWeb.AccessTimelineSqlTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias Polianka.Access.Timeline
  alias PoliankaWeb.Read.AccessTimeline

  defp run(db, sql, params) do
    {:ok, st} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(st, params)
    {:ok, rows} = Sqlite3.fetch_all(db, st)
    rows
  end

  test "a row whose payload is not valid JSON does not fail the query" do
    {:ok, db} = Sqlite3.open(":memory:")
    :ok = Sqlite3.execute(db, "CREATE TABLE events(ts TEXT, type TEXT, node TEXT, payload TEXT)")
    [type | _] = Timeline.types()

    for {n, payload} <- [{"s1", ~s({"session":"s1"})}, {"s2", "not json {"}, {"s3", nil}] do
      run(db, "INSERT INTO events VALUES('2026-01-01T00:00:00Z', ?1, ?2, ?3)", [type, n, payload])
    end

    rows = run(db, AccessTimeline.sql(), ["s1", 10])
    assert [[_, _, ^type, "s1", _]] = rows
  end
end
