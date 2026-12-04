defmodule Polianka.Topic.ExportTest do
  # architecture B2: a COPY of core.db becomes one topic.db per topic, verbatim, with blobs hardlinked
  use ExUnit.Case, async: false
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql
  alias Polianka.Topic.{Export, Inventory, Store}
  alias Polianka.Topic.Export.{Commands, Verify}

  @moduletag :tmp_dir

  @sha1 String.duplicate("a1", 32)
  @sha2 String.duplicate("b2", 32)
  @sha_missing String.duplicate("c3", 32)

  defp event(db, id, {topic, seq}, type, payload) do
    ts = "2026-12-01T10:00:" <> String.pad_leading(Integer.to_string(seq), 2, "0") <> "Z"

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO events (id, topic, seq, ts, received_at, type, class, origin, v, payload) VALUES (?1, ?2, ?3, ?4, ?4, ?5, 'fact', 'test', 1, ?6)",
        [id, topic, seq, ts, type, payload]
      )
  end

  defp cmd_created(db, seq, id, topic, ms) do
    rec = %{
      "edge" => "e1",
      "id" => id,
      "cmd" => %{"op" => "x", "topic" => topic},
      "created_ms" => ms,
      "status" => "pending"
    }

    event(db, "cc#{id}", {"_cmd:e1", seq}, "command.created", JSON.encode!(rec))
  end

  defp cmd_result(db, seq, id) do
    event(
      db,
      "cr#{id}",
      {"_cmd:e1", seq},
      "command.result",
      JSON.encode!(%{"cmd_id" => id, "status" => "ok", "result" => %{}})
    )
  end

  defp put_blob(db, dir, sha, body) do
    path = Path.join([dir, "blobs", String.slice(sha, 0, 2), String.slice(sha, 2..-1//1)])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, EventStore.zstd(body))

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO blobs (sha256, bytes, stored_bytes, origin, created_at) VALUES (?1, ?2, ?2, 'test', 'x')",
        [sha, byte_size(body)]
      )
  end

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "copy.db")
    {:ok, db} = Sqlite3.open(path)
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)

    event(db, "e1", {"t_a", 1}, "post.created", JSON.encode!(%{"id" => "p1", "blob" => "sha256:" <> @sha1}))
    event(db, "e2", {"t_a", 2}, "post.created", JSON.encode!(%{"id" => "p2", "sha256" => @sha2}))
    event(db, "e3", {"t_a", 3}, "session.stopped", "{}")
    event(db, "e4", {"t_b", 1}, "post.created", JSON.encode!(%{"id" => "p3"}))
    cmd_created(db, 1, "c-applied", "t_a", 10)
    cmd_result(db, 2, "c-applied")
    cmd_created(db, 3, "c-pending-a", "t_a", 20)
    cmd_created(db, 4, "c-pending-b", "t_b", 30)

    Sql.exec!(db, "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('session', 's1', 't_a', '{}', 1)")
    Sql.exec!(db, "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('session', 's9', 't_b', '{}', 1)")
    Sql.exec!(db, "INSERT INTO checkpoints (topic, seq, term, updated_ms) VALUES ('t_a', 2, x'00', 1)")
    put_blob(db, dir, @sha1, "first blob")
    put_blob(db, dir, @sha2, "second blob")
    Sqlite3.close(db)

    %{copy: path, out: Path.join(dir, "out")}
  end

  defp open(out, id) do
    {:ok, db} = Sqlite3.open(Path.join([out, "topics", id, "topic.db"]), mode: :readonly)
    db
  end

  defp rows(db, sql), do: Verify.rows(db, sql, [])

  test "exports user topics only, rows verbatim, no legacy checkpoint", %{copy: copy, out: out} do
    assert {:ok, %{topics: topics, failed: []}} = Export.run(copy, out, epoch: 7, at: "2026-12-03T00:00:00Z")
    assert Enum.map(topics, & &1["topic"]) == ["t_a", "t_b"]
    refute File.exists?(Path.join([out, "topics", "_cmd:e1"]))

    a = open(out, "t_a")

    assert rows(a, "SELECT id, seq, type FROM events ORDER BY seq") == [
             ["e1", 1, "post.created"],
             ["e2", 2, "post.created"],
             ["e3", 3, "session.stopped"]
           ]

    assert rows(a, "SELECT count(*) FROM checkpoints") == [[0]]
    assert rows(a, "SELECT id FROM entities") == [["s1"]]
    meta = Map.new(rows(a, "SELECT k, v FROM meta"), fn [k, v] -> {k, v} end)
    assert %{"schema_version" => "1", "topic_id" => "t_a", "head_seq" => "3", "epoch" => "7"} = meta
    Sqlite3.close(a)

    man = out |> Path.join("export.json") |> File.read!() |> JSON.decode!()
    assert man["epoch"] == 7 and man["schema_version"] == Store.schema_version()
  end

  test "transcripts of the topic's sessions and its projection checkpoints come along", %{copy: copy, out: out} do
    {:ok, db} = Sqlite3.open(copy)
    Sql.exec!(db, "UPDATE events SET node = 'sess_a' WHERE id = 'e2'")
    Sql.exec!(db, "UPDATE events SET node = 'sess_b' WHERE id = 'e4'")

    for {id, node} <- [{"sess_a:0", "sess_a"}, {"sess_a:1", "sess_a"}, {"sess_b:0", "sess_b"}, {"x:0", "other"}] do
      Sql.exec!(
        db,
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('transcript_entry', '#{id}', '#{node}', '{}', 1)"
      )
    end

    for key <- ["ckpt2:t_a", "ingest:t_a", "unmerged:t_a", "ckpt2:t_b"] do
      Sql.exec!(db, "INSERT INTO checkpoints (topic, seq, term, updated_ms) VALUES ('#{key}', 2, x'01', 1)")
    end

    Sqlite3.close(db)
    assert {:ok, %{failed: []}} = Export.run(copy, out, epoch: 1)
    a = open(out, "t_a")

    assert rows(a, "SELECT id, topic FROM entities WHERE kind = 'transcript_entry' ORDER BY id") == [
             ["sess_a:0", "sess_a"],
             ["sess_a:1", "sess_a"]
           ]

    assert rows(a, "SELECT topic, seq FROM checkpoints ORDER BY topic") == [
             ["ckpt2:t_a", 2],
             ["ingest:t_a", 2],
             ["unmerged:t_a", 2]
           ]

    Sqlite3.close(a)
  end

  test "event rowids and payload bytes are kept as in the source", %{copy: copy, out: out} do
    {:ok, src} = Sqlite3.open(copy, mode: :readonly)
    want = rows(src, "SELECT rowid, id, payload FROM events WHERE topic = 't_a' ORDER BY seq")
    Sqlite3.close(src)

    assert {:ok, _} = Export.run(copy, out, topic: "t_a")
    db = open(out, "t_a")
    assert rows(db, "SELECT rowid, id, payload FROM events ORDER BY seq") == want
    Sqlite3.close(db)
  end

  test "verify passes, then fails when a row is tampered with", %{copy: copy, out: out} do
    assert {:ok, _} = Export.run(copy, out)
    assert %{ok?: true, topics: [%{topic: "t_a", ok?: true}, %{topic: "t_b", ok?: true}]} = Verify.run(out)

    {:ok, db} = Sqlite3.open(Path.join([out, "topics", "t_a", "topic.db"]))
    Sql.exec!(db, "UPDATE events SET payload = '{\"id\":\"zzz\"}' WHERE id = 'e3'")
    Sqlite3.close(db)

    res = Verify.run(out, topic: "t_a")
    refute res.ok?
    assert res.failures != []
  end

  test "blobs the events name are hardlinked, copied with copy_blobs", %{copy: copy, out: out, tmp_dir: dir} do
    assert {:ok, %{topics: [a | _]}} = Export.run(copy, out, topic: "t_a")
    assert a["blobs"] == %{"named" => 2, "copied" => 2, "unresolved" => 0}
    src = Path.join([dir, "blobs", "a1", String.slice(@sha1, 2..-1//1)])
    dst = Path.join([out, "topics", "t_a", "blobs", "a1", String.slice(@sha1, 2..-1//1)])
    assert File.stat!(src).inode == File.stat!(dst).inode
    assert File.stat!(src).links >= 2

    out2 = Path.join(dir, "out2")
    assert {:ok, _} = Export.run(copy, out2, topic: "t_a", copy_blobs: true)
    dst2 = Path.join([out2, "topics", "t_a", "blobs", "a1", String.slice(@sha1, 2..-1//1)])
    assert File.read!(dst2) == File.read!(src)
    refute File.stat!(dst2).inode == File.stat!(src).inode
  end

  test "a blob file that is gone fails the topic: no export.json, dir removed", %{copy: copy, out: out, tmp_dir: dir} do
    File.rm!(Path.join([dir, "blobs", "a1", String.slice(@sha1, 2..-1//1)]))
    assert {:error, {:topics_failed, [%{"topic" => "t_a"}]}} = Export.run(copy, out, topic: "t_a")
    refute File.exists?(Path.join(out, "export.json"))
    refute File.exists?(Path.join([out, "topics", "t_a"]))

    assert {:error, _} = Export.run(copy, out, topic: "t_a", keep_failed: true)
    assert File.dir?(Path.join([out, "topics", "t_a"]))
  end

  test "names without an index row are counted as unresolved, not copied", %{copy: copy, out: out} do
    {:ok, db} = Sqlite3.open(copy)
    event(db, "e5", {"t_b", 2}, "post.created", JSON.encode!(%{"blob" => "sha256:" <> @sha_missing}))
    Sqlite3.close(db)

    assert {:ok, %{topics: topics}} = Export.run(copy, out, topic: "t_b")
    assert [%{"blobs" => %{"named" => 1, "copied" => 0, "unresolved" => 1}}] = topics
  end

  test "the hub command log is split by topic: applied to history, pending to pending_cmds.json", %{
    copy: copy,
    out: out
  } do
    assert {:ok, %{topics: [a, b]}} = Export.run(copy, out)
    assert a["commands"] == %{"applied" => 1, "pending" => 1}
    assert b["commands"] == %{"applied" => 0, "pending" => 1}

    db = open(out, "t_a")
    assert rows(db, "SELECT id, status FROM command_history") == [["c-applied", "ok"]]
    Sqlite3.close(db)

    pending = out |> Path.join("topics/t_a/pending_cmds.json") |> File.read!() |> JSON.decode!()
    assert [%{"id" => "c-pending-a", "cmd" => %{"op" => "x", "topic" => "t_a"}}] = pending
  end

  test "Commands.topic reads the topic from cmd or cmd args" do
    assert Commands.topic(%{"cmd" => %{"topic" => "t1"}}) == "t1"
    assert Commands.topic(%{"cmd" => %{"args" => %{"topic" => "t2"}}}) == "t2"
    assert Commands.topic(%{"cmd" => %{}}) == nil
    assert Commands.topic(%{}) == nil
  end

  test "the source copy is not modified", %{copy: copy, out: out} do
    before = File.read!(copy)
    assert {:ok, _} = Export.run(copy, out)
    assert File.read!(copy) == before
  end

  test "the live core.db is refused", %{copy: copy, out: out, tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.cp!(copy, Path.join(data, "core.db"))
    prev = System.get_env("POLIANKA_DATA")
    System.put_env("POLIANKA_DATA", data)

    try do
      assert {:error, {:live_store, _}} = Export.run(Path.join(data, "core.db"), out)
      assert {:error, {:live_store, _}} = Inventory.check_path(Path.join(data, "core.db"))
      refute File.exists?(out)
    after
      if prev, do: System.put_env("POLIANKA_DATA", prev), else: System.delete_env("POLIANKA_DATA")
    end
  end

  test "the export entry carries digest, event count and head seq", %{copy: copy, out: out} do
    assert {:ok, %{topics: [a | _]}} = Export.run(copy, out, topic: "t_a")
    assert is_binary(a["digest"]) and a["events"] == 3 and a["head_seq"] == 3
  end
end
