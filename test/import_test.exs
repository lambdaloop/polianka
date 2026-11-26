defmodule Polianka.ImportTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias Polianka.{EventStore, Import}
  alias Polianka.EventStore.Reader
  alias Polianka.Topic.Ingest

  @moduletag :tmp_dir
  @hub Path.expand("../var/import/hub.db", __DIR__)

  defp store(dir) do
    {:ok, s} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)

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
        do:
          exec(db, "INSERT INTO events VALUES(?1,?2,?3,?4,'g',?5,?5,?6,'infra',NULL,'ext',?7)", [
            id,
            t,
            seq,
            node,
            "2026-01-01T00:00:00Z",
            type,
            p
          ])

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

  test "imports events, last snapshot only, drops §4.2 types, upcasts, transcript, blobs; delta resumes", %{
    tmp_dir: dir
  } do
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

  test "refreshes the TS ack and committed out-of-order receipts on the final delta", %{tmp_dir: dir} do
    {hub, _, _, _} = fake_hub(dir)
    s = store(Path.join(dir, "out"))
    assert {:ok, %{events: 3}} = Import.run(hub, s, blobs: false)
    assert Reader.checkpoint_get(s, "ingest:t1") == nil

    {:ok, db} = Sqlite3.open(hub)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE topic_ingest (
        topic TEXT PRIMARY KEY, contiguous_high INTEGER NOT NULL, max_seen INTEGER NOT NULL,
        gaps TEXT NOT NULL DEFAULT '[]', last_event_at TEXT
      );
      INSERT INTO topic_ingest VALUES ('t1', 5, 8, '[[4,5]]', NULL);
      INSERT INTO topic_ingest VALUES ('t2', 1, 1, '[]', NULL);
      INSERT INTO events VALUES ('e6','t1',7,'n1','g','ts','ts','session.created','infra',NULL,'ext','{}');
      INSERT INTO events VALUES ('e8','t1',9,'n1','g','ts','ts','session.created','infra',NULL,'hub','{}');
      """)

    exec(db, "INSERT INTO events VALUES ('e7','t1',8,'n1','g','ts','ts',?1,'infra',NULL,'ext','{}')", [
      hd(Polianka.Protocol.Generated.dropped_events())
    ])

    Sqlite3.close(db)

    assert {:ok, %{events: 2, skipped_dropped: 1}} = Import.run(hub, s, blobs: false)

    assert {4, %Ingest{ch: 5, max_seen: 8, above: above, gap_since: nil} = cursor} =
             Reader.checkpoint_get(s, "ingest:t1")

    assert above == MapSet.new([7, 8])
    assert Ingest.contiguous_high(Ingest.note(cursor, 6)) == 8
    assert Reader.checkpoint_get(s, "ingest:t2") == {1, %Ingest{ch: 1, max_seen: 1}}

    {:ok, db} = Sqlite3.open(hub)
    exec(db, "UPDATE topic_ingest SET contiguous_high = 8, gaps = '[[4,5],[6,6]]' WHERE topic = 't1'")
    Sqlite3.close(db)

    assert {:ok, %{events: 0}} = Import.run(hub, s, blobs: false)
    assert Reader.checkpoint_get(s, "ingest:t1") == {4, %Ingest{ch: 8, max_seen: 8}}
  end

  test "final transcript refresh includes in-place edits that a rowid delta misses", %{tmp_dir: dir} do
    {hub, _, _, _} = fake_hub(dir)
    s = store(Path.join(dir, "out"))
    assert {:ok, %{transcript: 1}} = Import.run(hub, s, blobs: false)

    {:ok, db} = Sqlite3.open(hub)

    exec(db, "UPDATE transcript_entries SET ord = 2, body = ?1 WHERE node = 'n1' AND entry_id = 'x1'", [
      ~s({"text":"edited"})
    ])

    exec(db, "INSERT INTO transcript_entries VALUES('n1','x0',1,'ts','msg','user','{}')")
    Sqlite3.close(db)

    assert {:ok, %{events: 0, transcript: 1}} = Import.run(hub, s, blobs: false)
    assert %{"ord" => 1, "body" => %{"text" => "hi"}} = Reader.entity_get(s, "transcript_entry", "n1/x1")

    assert {:ok, %{events: 0, transcript: 2}} = Import.run(hub, s, blobs: false, refresh_transcript: true)
    assert %{"ord" => 2, "body" => %{"text" => "edited"}} = Reader.entity_get(s, "transcript_entry", "n1/x1")
    assert %{"ord" => 1} = Reader.entity_get(s, "transcript_entry", "n1/x0")
    assert {:ok, %{events: 0, transcript: 0}} = Import.run(hub, s, blobs: false)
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
