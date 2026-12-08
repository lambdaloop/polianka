defmodule Polianka.Scripts.HubDbReadTest do
  # priv/scripts/hub_db_read.py against a scratch sqlite db: a SELECT and a read pragma print JSON; a write,
  # ATTACH or a pragma set exits 2 and leaves the rows as they were; a missing db is not created.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("priv/scripts/hub_db_read.py")

  setup ctx do
    db = Path.join(ctx.tmp_dir, "core.db")

    make =
      "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('create table t (id integer, v text)'); c.executemany('insert into t values (?,?)', [(1,'a'),(2,'b')]); c.commit()"

    {_, 0} = System.cmd("python3", ["-c", make, db], stderr_to_stdout: true, env: [])
    %{db: db}
  end

  defp read(db, sql), do: System.cmd("python3", [@script, db, sql], stderr_to_stdout: true, env: [])

  test "a SELECT prints its columns and rows as JSON", ctx do
    assert {out, 0} = read(ctx.db, "select id, v from t order by id")
    assert Jason.decode!(out) == %{"columns" => ["id", "v"], "rows" => [[1, "a"], [2, "b"]]}
  end

  test "a read pragma runs, for a table's columns", ctx do
    assert {out, 0} = read(ctx.db, "pragma table_info(t)")
    assert %{"rows" => [[0, "id" | _], [1, "v" | _]]} = Jason.decode!(out)
  end

  test "a write, ATTACH, or a pragma set is refused with exit 2, and the rows stay", ctx do
    for sql <- [
          "delete from t",
          "update t set v = 'x'",
          "insert into t values (3, 'c')",
          "pragma user_version = 5",
          "attach 'x.db' as x",
          "create table z (a)"
        ] do
      assert {out, 2} = read(ctx.db, sql), sql
      assert out =~ "refused", sql
    end

    assert {out, 0} = read(ctx.db, "select count(*) as n from t")
    assert Jason.decode!(out)["rows"] == [[2]]
  end

  test "a missing db is an error and is not created", ctx do
    missing = Path.join(ctx.tmp_dir, "nope.db")
    assert {_, 1} = read(missing, "select 1")
    refute File.exists?(missing)
  end
end
