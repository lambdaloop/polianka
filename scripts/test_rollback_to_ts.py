"""Run with the TS hub's Python: python path/to/test_rollback_to_ts.py."""

from contextlib import closing
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import unittest

from polianka_hub import eventlog, reduce
from polianka_hub.db import Database

from rollback_to_ts import Conflict, rollback

AT = "2026-01-01T00:00:00Z"
CORE_SCHEMA = """
CREATE TABLE events (
    rowid INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, topic TEXT NOT NULL, seq INTEGER NOT NULL,
    node TEXT, gen TEXT, ts TEXT NOT NULL, received_at TEXT NOT NULL, type TEXT NOT NULL,
    class TEXT NOT NULL, takeaway TEXT, origin TEXT NOT NULL, v INTEGER NOT NULL,
    payload TEXT NOT NULL, ext_seq INTEGER, UNIQUE(topic,seq)
);
CREATE TABLE entities (
    rowid INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL, topic TEXT,
    data TEXT NOT NULL, updated_ms INTEGER NOT NULL, UNIQUE(kind,id)
);
CREATE TABLE blobs (
    sha256 TEXT PRIMARY KEY, bytes INTEGER NOT NULL, stored_bytes INTEGER NOT NULL,
    mime TEXT, origin TEXT NOT NULL, created_at TEXT NOT NULL
);
"""


class RollbackTest(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(tmp)
        self.ts = self.root / "hub.db"
        self.core = self.root / "core.db"
        self.out = self.root / "new.db"
        self.ts_db = Database(self.ts, network_fs=False)
        self.addCleanup(self.ts_db.conn.close)
        self.ts_db.migrate()
        self.ts_db.x("INSERT INTO enroll_tokens(token_sha256,expires_at) VALUES('untouched',?)", (AT,))
        self.ts_db.meta_set("sentinel", "keep")
        self.ts_db.x("INSERT INTO transcript_cursor VALUES('node','old',?,1)", (AT,))
        self.ts_db.x("INSERT INTO transcript_entries VALUES('node','old',0,?,'user','user','{\"text\":\"old\"}')", (AT,))
        self.ts_db.x("INSERT INTO transcript_entries VALUES('other','ts-only',0,?,'user','user','{}')", (AT,))
        # Put two preserved events in the baseline, including one the importer upcasts.
        self.ts_db.x("INSERT INTO events(rowid,id,topic,seq,ts,received_at,type,class,origin,payload) "
                     "VALUES(7,'old','topic',1,?,?,'turn.ended','infra','ext','{\"tools_used\":{\"read\":2}}')",
                     (AT, AT))
        self.ts_db.x("INSERT INTO events(rowid,id,topic,seq,ts,received_at,type,class,origin,payload) "
                     "VALUES(8,'snapshot-kept-in-ts','topic',NULL,?,?,'node.snapshot','infra','snapshot','{}')", (AT, AT))
        eventlog.advance_ingest(self.ts_db, "topic", 1)
        self.ts_db.x("UPDATE topic_ingest SET last_event_at=? WHERE topic='topic'", (AT,))
        self.conn = sqlite3.connect(self.core)
        self.addCleanup(self.conn.close)
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.execute("PRAGMA wal_autocheckpoint=0")
        self.conn.executescript(CORE_SCHEMA)
        self.conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        self.event(7, 'old', 1, 'turn.ended', {"tools_used": ["read"]}, ext_seq=1)
        self.entry('old', 0)

    def event(self, rowid, id, seq, kind, payload, *, origin="ext", ext_seq=None):
        self.conn.execute("INSERT INTO events VALUES(?,?, 'topic', ?, NULL,NULL,?,?,?,'infra',NULL,?,2,?,?)",
                          (rowid, id, seq, AT, AT, kind, origin, json.dumps(payload), ext_seq))
        self.conn.commit()

    def entry(self, entry_id, ordinal, **fields):
        data = dict(node="node", entry_id=entry_id, ord=ordinal, ts=AT, kind="user", role="user",
                    body={"text": entry_id})
        data.update(fields)
        self.conn.execute("INSERT INTO entities(kind,id,topic,data,updated_ms) VALUES('transcript_entry',?,'node',?,0)",
                          (f"node/{entry_id}", json.dumps(data)))
        self.conn.commit()

    def command(self, cid, **fields):
        data = dict(id=cid, op='rpc', args={'rpc': {'type': 'prompt'}}, node='node', actor='human',
                    via='web', idem_key=f'idem-{cid}', created_at=AT, queueable=True,
                    durable=False, status='queued', expires_at=AT)
        data.update(fields)
        self.conn.execute("INSERT INTO entities(kind,id,topic,data,updated_ms) VALUES('hub_command',?,'topic',?,0)",
                          (cid, json.dumps(data)))
        self.conn.commit()
        return data

    def test_merge_commands_and_fail_unsafe_replay(self):
        sent = self.command('sent', queueable=False, status='sent', gen='g', sent_at=AT)
        self.command('replayable', status='sent', gen='g', sent_at=AT, durable=True, expires_at=None)
        self.command('queued')
        done = self.command('done', status='failed', error='refused', detail='why', data={'output': [1]}, done_at=AT)
        self.ts_db.x("INSERT INTO commands(id,topic,node,op,args,actor,via,queueable,state,idem_key,created_at,web_session) "
                     "VALUES('done','topic','node','rpc',?,'human','web',1,'queued',?,?,'preserved')",
                     (json.dumps(done['args']), done['idem_key'], AT))
        stats = rollback(self.ts, self.core, self.out)
        self.assertEqual((stats['new_commands'], stats['updated_commands'], stats['unknown_delivery_commands']), (3, 1, 1))
        with closing(sqlite3.connect(self.out)) as out:
            out.row_factory = sqlite3.Row
            rows = {r['id']: r for r in out.execute('SELECT * FROM commands')}
            self.assertEqual((rows['sent']['state'], rows['sent']['error']), ('failed', 'cutover_unknown_delivery'))
            self.assertTrue(rows['sent']['done_at'])
            for key in ('node', 'op', 'actor', 'via', 'idem_key', 'created_at', 'queueable', 'durable', 'gen', 'sent_at', 'expires_at'):
                self.assertEqual(rows['sent'][key], sent[key], key)
            self.assertEqual(json.loads(rows['sent']['args']), sent['args'])
            self.assertEqual((rows['done']['error'], rows['done']['detail'], rows['done']['done_at'], rows['done']['web_session']),
                             ('refused', 'why', AT, 'preserved'))
            self.assertEqual(json.loads(rows['done']['result']), done['data'])
            self.assertEqual((rows['replayable']['state'], rows['replayable']['durable'], rows['queued']['state']), ('sent', 1, 'queued'))

    def test_command_idempotency_collision_fails_closed(self):
        self.command('one', idem_key='same')
        self.command('two', idem_key='same')
        with self.assertRaisesRegex(Conflict, 'command two:.*idem_key'):
            rollback(self.ts, self.core, self.out)
        self.assertFalse(self.out.exists())

    def test_cursor_preserves_base_and_stops_at_undeclared_hole(self):
        later = '2026-02-01T00:00:00Z'
        gap = [[3, 4, AT, 'hub', 'pruned']]
        self.ts_db.x("UPDATE topic_ingest SET contiguous_high=2,max_seen=12,last_event_at=?,gaps=? WHERE topic='topic'",
                     (later, json.dumps(gap)))
        self.ts_db.x("INSERT INTO topic_ingest(topic,contiguous_high,max_seen) VALUES('base-only',21,23)")
        self.event(9, 'five', 20, 'unknown', {}, ext_seq=5)
        self.event(10, 'seven', 21, 'unknown', {}, ext_seq=7)
        self.event(11, 'snapshot', 22, 'unknown', {}, origin='snapshot', ext_seq=6)
        rollback(self.ts, self.core, self.out)
        with closing(sqlite3.connect(self.out)) as out:
            self.assertEqual(out.execute("SELECT contiguous_high,max_seen,last_event_at,gaps FROM topic_ingest WHERE topic='topic'").fetchone(),
                             (5, 12, later, json.dumps(gap)))
            self.assertEqual(out.execute("SELECT contiguous_high,max_seen FROM topic_ingest WHERE topic='base-only'").fetchone(), (21, 23))

    def test_wal_backup_and_tail_reduction(self):
        self.event(8, 'hello', 9, 'topic.hello', {"topic": {"id": "topic", "name": "restored"}}, ext_seq=3)
        self.event(9, 'gap', 10, 'replay_gap', {"from": 2, "to": 2}, origin='elixir', ext_seq=3)
        self.event(10, 'new-snapshot', 11, 'node.snapshot', {}, origin='snapshot', ext_seq=3)
        self.event(11, 'unknown', 12, 'future.kind', {}, origin='hub')
        self.entry('new', 1)
        db_inputs = [self.ts, Path(f"{self.ts}-wal"), self.core, Path(f"{self.core}-wal")]
        before = [f.read_bytes() for f in db_inputs]
        self.assertGreater(len(before[-1]), 0)
        stats = rollback(self.ts, self.core, self.out)
        self.assertEqual([f.read_bytes() for f in db_inputs], before)
        self.assertEqual((stats["existing_events"], stats["new_events"], stats["new_transcript_entries"]), (1, 4, 1))
        self.assertEqual(stats["unknown_event_types"], {"future.kind": 1})
        with closing(sqlite3.connect(self.out)) as out:
            self.assertEqual(out.execute("SELECT id,seq,origin FROM events ORDER BY rowid").fetchall(), [
                ('old', 1, 'ext'), ('snapshot-kept-in-ts', None, 'snapshot'), ('hello', 3, 'ext'),
                ('gap', None, 'hub'), ('new-snapshot', None, 'snapshot'), ('unknown', None, 'hub'),
            ])
            self.assertEqual(out.execute("SELECT payload FROM events WHERE rowid=7").fetchone()[0],
                             '{"tools_used":{"read":2}}')
            self.assertEqual(out.execute("SELECT name FROM topics").fetchone(), ('restored',))
            self.assertEqual(out.execute("SELECT contiguous_high,max_seen,last_event_at FROM topic_ingest").fetchone(), (3, 3, AT))
            self.assertEqual(out.execute("SELECT token_sha256 FROM enroll_tokens").fetchone(), ('untouched',))
            self.assertEqual(out.execute("SELECT value FROM meta WHERE key='sentinel'").fetchone(), ('keep',))
            self.assertEqual(out.execute("SELECT last_entry_id,complete FROM transcript_cursor").fetchone(), ('old', 1))
            self.assertEqual(out.execute("SELECT entry_id,ord FROM transcript_entries ORDER BY node,ord").fetchall(),
                             [('old', 0), ('new', 1), ('ts-only', 0)])
        previous = self.out.read_bytes()
        with self.assertRaises(FileExistsError):
            rollback(self.ts, self.core, self.out)
        self.assertEqual(self.out.read_bytes(), previous)

    def test_event_sequence_collision(self):
        self.event(10, 'different-id', 2, 'unknown', {}, ext_seq=1)
        with self.assertRaisesRegex(Conflict, 'ext_seq=1.*UNIQUE'):
            rollback(self.ts, self.core, self.out)
        self.assertFalse(self.out.exists())

    def test_event_id_collision(self):
        self.conn.execute("UPDATE events SET payload='{}' WHERE id='old'")
        self.conn.commit()
        with self.assertRaisesRegex(Conflict, 'event ID collision: old'):
            rollback(self.ts, self.core, self.out)
        self.assertFalse(self.out.exists())

    def test_transcript_duplicate_trial_ordinal_fails_closed(self):
        self.entry('other-id', 0)
        with self.assertRaisesRegex(Conflict, 'duplicate trial transcript ordinal'):
            rollback(self.ts, self.core, self.out)
        self.assertFalse(self.out.exists())

    def test_transcript_rewrite_and_partial_trial_reorder(self):
        later = '2026-02-01T00:00:00Z'
        for eid, pos in [('retained-a', 1), ('retained-b', 2), ('retained-c', 6)]:
            self.ts_db.x("INSERT INTO transcript_entries VALUES('node',?,?,?,'user','user',?)",
                         (eid, pos, AT, json.dumps({'text': eid})))
        self.conn.execute("DELETE FROM entities WHERE kind='transcript_entry'")
        self.entry('old', 2, ts=later, kind='assistant', role='assistant', body={'text': 'rewritten'})
        self.entry('new', 1)
        stats = rollback(self.ts, self.core, self.out)
        self.assertEqual(tuple(stats[f'{action}_transcript_entries'] for action in ('new', 'updated', 'shifted')),
                         (1, 1, 2))
        with closing(sqlite3.connect(self.out)) as out:
            self.assertEqual(out.execute("SELECT entry_id,ord FROM transcript_entries WHERE node='node' ORDER BY ord").fetchall(),
                             [('new', 1), ('old', 2), ('retained-a', 3), ('retained-b', 4), ('retained-c', 6)])
            ts, kind, role, body = out.execute("SELECT ts,kind,role,body FROM transcript_entries WHERE entry_id='old'").fetchone()
            self.assertEqual((ts, kind, role, json.loads(body)), (later, 'assistant', 'assistant', {'text': 'rewritten'}))
            self.assertEqual(out.execute("SELECT body FROM transcript_entries WHERE entry_id='retained-b'").fetchone(),
                             (json.dumps({'text': 'retained-b'}),))
            self.assertEqual(out.execute("SELECT last_entry_id,complete FROM transcript_cursor WHERE node='node'").fetchone(),
                             ('old', 1))

    def test_reducer_failure_not_published(self):
        self.event(10, 'invalid', 2, 'topic.hello', {"topic": ["not a topic"]}, ext_seq=2)
        with self.assertRaisesRegex(Conflict, 'TS reducer failed for event invalid'):
            rollback(self.ts, self.core, self.out)
        self.assertFalse(self.out.exists())

    @unittest.skipUnless(shutil.which('zstd'), 'zstd not installed')
    def test_blobs_overlay_and_omission(self):
        data = b'known blob content\n'
        sha = hashlib.sha256(data).hexdigest()
        core_blobs = self.root / 'core-blobs'
        source = core_blobs / sha[:2] / sha[2:]
        source.parent.mkdir(parents=True)
        compressed = subprocess.run(['zstd', '-qc'], input=data, capture_output=True, check=True).stdout
        source.write_bytes(compressed)
        self.conn.execute('INSERT INTO blobs VALUES(?,?,?,?,?,?)', (sha, len(data), len(compressed), 'text/plain', 'elixir', AT))
        self.conn.commit()
        self.assertEqual(rollback(self.ts, self.core, self.root / 'without-overlay.db')['omitted_blobs'], 1)
        overlay = self.root / 'overlay'
        failed = self.root / 'bad-overlay'
        source.write_bytes(b'not a zstd frame')
        with self.assertRaisesRegex(Conflict, 'stored blob size mismatch'):
            rollback(self.ts, self.core, self.out, core_blobs=core_blobs, output_blobs=failed)
        self.assertFalse(failed.exists())
        self.assertFalse(self.out.exists())
        source.write_bytes(compressed)
        self.assertEqual(rollback(self.ts, self.core, self.out, core_blobs=core_blobs, output_blobs=overlay)['new_blobs'], 1)
        self.assertEqual((overlay / sha[:2] / sha[2:4] / sha).read_bytes(), data)
        with closing(sqlite3.connect(self.out)) as out:
            self.assertEqual(out.execute('SELECT sha256,state,received FROM blobs').fetchone(), (sha, 'complete', len(data)))

    @unittest.skipUnless(shutil.which('zstd'), 'zstd not installed')
    def test_ts_blob_copy_verifies_before_publish_and_never_replaces(self):
        data = b'correct bytes'
        bad = b'incorrect byt'
        sha = hashlib.sha256(data).hexdigest()
        core_blobs, ts_blobs = self.root / 'core-blobs', self.root / 'ts-blobs'
        src, dst = core_blobs / sha[:2] / sha[2:], ts_blobs / sha[:2] / sha[2:4] / sha
        src.parent.mkdir(parents=True)
        ts_blobs.mkdir()

        def stage(content):
            compressed = subprocess.run(['zstd', '-qc'], input=content, capture_output=True, check=True).stdout
            src.write_bytes(compressed)
            self.conn.execute('INSERT OR REPLACE INTO blobs VALUES(?,?,?,?,?,?)',
                              (sha, len(data), len(compressed), None, 'elixir', AT))
            self.conn.commit()

        options = dict(core_blobs=core_blobs, ts_blobs=ts_blobs)
        stage(bad)
        with self.assertRaisesRegex(Conflict, 'size/hash mismatch'):
            rollback(self.ts, self.core, self.out, **options)
        self.assertEqual(list(dst.parent.iterdir()), [])
        self.assertFalse(self.out.exists())
        stage(data)
        dst.write_bytes(bad)
        with self.assertRaisesRegex(Conflict, 'size/hash mismatch'):
            rollback(self.ts, self.core, self.out, **options)
        self.assertEqual(dst.read_bytes(), bad)
        dst.unlink()
        rollback(self.ts, self.core, self.out, **options)
        before = dst.stat()
        self.assertEqual(dst.read_bytes(), data)
        rollback(self.ts, self.core, self.root / 'second.db', **options)
        self.assertEqual((dst.stat().st_ino, dst.stat().st_mtime_ns), (before.st_ino, before.st_mtime_ns))


if __name__ == '__main__':
    unittest.main()
