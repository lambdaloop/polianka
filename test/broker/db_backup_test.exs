defmodule Polianka.Broker.DbBackupTest do
  @moduledoc "A run that names a hub database copies it first: a copy per write, never over an old one, and a failed copy stops the run."
  use ExUnit.Case, async: true
  alias Polianka.Broker.Safeguard

  @moduletag :tmp_dir
  @now ~U[2026-12-08 23:30:00Z]

  setup ctx do
    data = Path.join(ctx.tmp_dir, "data")
    File.mkdir_p!(data)
    db = Path.join(data, "core.db")
    File.write!(db, "db")
    Polianka.Config.put_test(:data_dir, data)
    %{data: data, db: db}
  end

  defp copy_ok(db, copy) do
    File.cp!(db, copy)
    {:ok, File.stat!(copy).size}
  end

  defp write_rec(ctx),
    do: %{
      "class" => "data_delete",
      "cwd" => ctx.data,
      "paths" => [ctx.db],
      "argv" => ["sqlite3", ctx.db, "DELETE FROM t"]
    }

  test "a write that names a hub db copies it first and records the copy", ctx do
    out = Safeguard.before(write_rec(ctx), vacuum: &copy_ok/2, now: @now)

    assert [%{"db" => db, "copy" => copy, "bytes" => 2}] = out["db_backups"]
    assert db == ctx.db
    assert copy == Path.join([ctx.data, "backups", "pre-write", "20261208T233000Z-core.db"])
    assert File.read!(copy) == "db"
  end

  test "a backup never overwrites an existing copy", ctx do
    dir = Path.join([ctx.data, "backups", "pre-write"])
    File.mkdir_p!(dir)
    old = Path.join(dir, "20261208T233000Z-core.db")
    File.write!(old, "old")

    assert %{"error" => err} = Safeguard.before(write_rec(ctx), vacuum: &copy_ok/2, now: @now)
    assert err =~ "already exists"
    assert File.read!(old) == "old"
  end

  test "a failed backup is an error, so the run does not start", ctx do
    fail = fn _db, _copy -> {:error, "disk full"} end

    assert %{"error" => "backup of " <> _ = err} = Safeguard.before(write_rec(ctx), vacuum: fail, now: @now)
    assert err =~ "disk full"
  end

  test "a db outside the hub dirs, or a backup copy, is not copied", ctx do
    other = Path.join(ctx.tmp_dir, "scratch.db")
    File.write!(other, "x")
    bk_dir = Path.join([ctx.data, "backups", "pre-write"])
    File.mkdir_p!(bk_dir)
    bk = Path.join(bk_dir, "old.db")
    File.write!(bk, "x")

    for p <- [other, bk] do
      rec = %{"class" => "data_delete", "cwd" => ctx.tmp_dir, "paths" => [p], "argv" => ["rm", p]}
      assert Safeguard.before(rec, vacuum: &copy_ok/2, now: @now) == %{}
    end
  end
end
