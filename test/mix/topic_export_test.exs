defmodule Mix.Tasks.Topic.ExportTest do
  # architecture B2: the mix tasks wrap Export.run and Verify.run
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias Exqlite.Sqlite3
  alias Mix.Tasks.Topic.Export, as: ExportTask
  alias Mix.Tasks.Topic.Verify, as: VerifyTask
  alias Polianka.EventStore.Sql

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "copy.db")
    {:ok, db} = Sqlite3.open(path)
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO events (id, topic, seq, ts, received_at, type, class, origin, v, payload) VALUES ('e1', 't_a', 1, '2026-12-01T10:00:00Z', '2026-12-01T10:00:00Z', 'post.created', 'fact', 'test', 1, '{}')",
        []
      )

    Sqlite3.close(db)
    %{copy: path, out: Path.join(dir, "out")}
  end

  test "export then verify, with json output", %{copy: copy, out: out} do
    text = capture_io(fn -> ExportTask.run([copy, "--out", out, "--all", "--json"]) end)
    assert %{"topics" => [%{"topic" => "t_a", "events" => 1}]} = JSON.decode!(String.trim(text))
    assert File.exists?(Path.join(out, "export.json"))

    shell = capture_io(fn -> VerifyTask.run([out]) end)
    assert shell =~ "t_a"
  end

  test "missing --out raises the usage line", %{copy: copy} do
    assert_raise Mix.Error, ~r/usage: mix topic.export/, fn -> ExportTask.run([copy, "--all"]) end
  end
end
