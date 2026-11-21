defmodule Polianka.ImportTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias Polianka.{EventStore, Import}
  alias Polianka.EventStore.Reader

  @moduletag :tmp_dir
  @hub Path.expand("../var/import/hub.db", __DIR__)

  defp store(dir) do
    {:ok, s} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)
    s
  end

  defp exec(db, sql, params \\ []) do
    {:ok, st} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(st, params)
    :done = Sqlite3.step(db, st)
  end

  defp fake_hub(dir) do
    path = Path.join(dir, "hub.db")
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE events(id TEXT, topic TEXT, seq INTEGER, node TEXT, gen TEXT, ts TEXT, received_at TEXT,
        type TEXT, class TEXT, takeaway TEXT, origin TEXT, payload TEXT);
      CREATE TABLE transcript_entries(node TEXT, entry_id TEXT, ord INTEGER, ts TEXT, kind TEXT, role TEXT, body TEXT,
        PRIMARY KEY(node, entry_id));
      CREATE TABLE blobs(sha256 TEXT PRIMARY KEY, bytes INTEGER, mime TEXT, state TEXT, received INTEGER,
        origin TEXT, created_at TEXT);
      """)

    dropped = hd(Polianka.Protocol.Generated.dropped_events())

    rows = [
      {"e1", "t1", 1, "n1", "node.snapshot", ~s({"a":1})},
      {"e2", "t1", 2, "n1", "turn.ended", ~s({"tools_used":{"bash":1}})},
      {"e3", "t1", 3, "n1", "node.snapshot", ~s({"a":2})},
      {"e4", "t2", nil, "n2", dropped, ~s({})},
      {"e5", "t2", 1, "n2", "session.created", ~s({})}
    ]

    for {id, t, seq, node, type, p} <- rows,
        do: exec(db, "INSERT INTO events VALUES(?1,?2,?3,?4,'g',?5,?5,?6,'infra',NULL,'ext',?7)", [id, t, seq, node, "2026-01-01T00:00:00Z", type, p])

    exec(db, "INSERT INTO transcript_entries VALUES('n1','x1',1,'ts','msg','user','{\"text\":\"hi\"}')")
    blob = "blob bytes"
    sha = :crypto.hash(:sha256, blob) |> Base.encode16(case: :lower)
    src = Path.join([dir, "blobs", String.slice(sha, 0, 2), String.slice(sha, 2, 2)])
    File.mkdir_p!(src)
    File.write!(Path.join(src, sha), blob)
    exec(db, "INSERT INTO blobs VALUES(?1, 10, 'text/plain', 'complete', 10, 'ext', 'ts')", [sha])
    exec(db, "INSERT INTO blobs VALUES(?1, 10, 'text/plain', 'complete', 10, 'ext', 'ts')", [String.duplicate("a", 64)])
    Sqlite3.close(db)
    {path, db, sha, blob}
  end

  test "imports events, last snapshot only, drops §4.2 types, upcasts, transcript, blobs; delta resumes", %{tmp_dir: dir} do
    {hub, _, sha, blob} = fake_hub(dir)
    s = store(Path.join(dir, "out"))
    assert {:ok, st} = Import.run(hub, s)
    assert %{events: 3, skipped_dropped: 1, skipped_snapshots: 1, transcript: 1, blobs: 1, blobs_missing: 1} = st

    {:ok, evs} = Reader.read(s, "t1", 0, 10)
    assert Enum.map(evs, & &1["id"]) == ["e2", "e3"]
    # the store numbers every event; the hub's seq (the ext's own counter) is kept as ext_seq
    assert Enum.map(evs, & &1["seq"]) == [1, 2]
    assert Enum.map(evs, & &1["ext_seq"]) == [2, 3]
    assert Reader.last_ext_seq(s, "t1") == 3
    assert hd(evs)["payload"]["tools_used"] == ["bash"]
    assert hd(evs)["origin"] == "ext"
    assert [%{"seq" => 1, "id" => "e5", "ext_seq" => 1}] = elem(Reader.read(s, "t2", 0, 10), 1)
    assert %{"role" => "user", "body" => %{"text" => "hi"}} = Reader.entity_get(s, "transcript_entry", "n1/x1")
    assert {:ok, ^blob} = Polianka.Blobs.get(sha, store: s)

    # delta: a new event in the hub → only it is copied
    {:ok, db} = Sqlite3.open(hub)
    exec(db, "INSERT INTO events VALUES('e6','t2',2,'n2','g','ts','ts','session.created','infra',NULL,'ext','{}')")
    Sqlite3.close(db)
    assert {:ok, %{events: 1, transcript: 0, blobs: 0}} = Import.run(hub, s)
    assert Reader.count(s) == 4
  end

  @tag :slow
  @tag timeout: 1_800_000
  test "full import of var/import/hub.db", %{tmp_dir: dir} do
    s = store(dir)
    {:ok, st} = Import.run(@hub, s, blobs: false)
    IO.puts("\nfull import: #{inspect(st)}; core.db #{File.stat!(Path.join(dir, "core.db")).size} bytes")
    assert Reader.count(s) == st.events
  end
end
