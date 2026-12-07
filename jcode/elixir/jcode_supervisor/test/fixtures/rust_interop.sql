-- Dump of the db jcode Rust's interop_fixture test writes (supervisor_link_records.rs), loaded by the
-- interop test in records_test.exs. Regenerate after a change to the Rust record writes:
--   JCODE_RECORDS_INTEROP_DB=/tmp/interop.db cargo test -p jcode-app-core \
--     supervisor_link::records::tests::interop_fixture -- --ignored
--   python3 -c "import sqlite3; print('\n'.join(sqlite3.connect('/tmp/interop.db').iterdump()))"
BEGIN TRANSACTION;
CREATE TABLE record_cursors (
  reader TEXT NOT NULL, source TEXT NOT NULL, seq INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
  PRIMARY KEY (reader, source));
CREATE TABLE records (
  seq INTEGER NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL, half TEXT NOT NULL,
  topic TEXT, owner TEXT, writer TEXT, version INTEGER NOT NULL, seen_version INTEGER,
  state TEXT, parent TEXT, data TEXT NOT NULL, reason TEXT, deadline_ms INTEGER,
  schema_v INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
  PRIMARY KEY (kind, id, half));
INSERT INTO "records" VALUES(1,'switch','task:box','wanted','box','node:box','hub',1,NULL,'active',NULL,'{"mode":"new"}',NULL,NULL,1,1);
INSERT INTO "records" VALUES(2,'switch','schedule:box','wanted','box','node:box','hub',1,NULL,'active',NULL,'{"mode":"new"}',NULL,NULL,1,1);
INSERT INTO "records" VALUES(3,'task','t1','request','box','jcode:supervisor','jcode:s1',1,NULL,'new','session_run:s1','{"command":{"cwd":"/tmp","shell":"sleep 1"},"effect_key":"task:t1","files":{"output":"/tmp/o","status":"/tmp/s"},"notify":true,"session_id":"s1","wake":false}','task.start',NULL,1,1796670303457);
INSERT INTO "records" VALUES(5,'task','t2','request','box','jcode:supervisor','jcode:s1',2,NULL,'cancelled','session_run:s1','{"command":{"cwd":"/tmp","shell":"sleep 1"},"effect_key":"task:t2","files":{"output":"/tmp/o","status":"/tmp/s"},"notify":true,"session_id":"s1","wake":false}','task.cancel',NULL,1,1796670303459);
INSERT INTO "records" VALUES(6,'schedule','c1','wanted','box','jcode:supervisor','jcode:s1',1,NULL,'active',NULL,'{"at":"2030-01-01T00:00:00Z","priority":"normal","schedule_id":"c1","session_id":"s1","target":"resume","task":"check"}','schedule.create',1893456000000,1,1796670303460);
INSERT INTO "records" VALUES(8,'schedule','c2','wanted','box','jcode:supervisor','jcode:s1',2,NULL,'ending',NULL,'{"at":"2030-01-01T00:00:00Z","priority":"normal","schedule_id":"c2","session_id":"s1","target":"resume","task":"check"}','schedule.cancel',1893456000000,1,1796670303461);
CREATE TABLE records_seq (one INTEGER PRIMARY KEY CHECK (one = 1), seq INTEGER NOT NULL);
INSERT INTO "records_seq" VALUES(1,8);
CREATE UNIQUE INDEX records_seq_ix ON records(seq);
CREATE INDEX records_topic_seq ON records(topic, seq);
CREATE INDEX records_parent ON records(parent) WHERE parent IS NOT NULL;
CREATE INDEX records_open ON records(kind, state) WHERE half = 'request';
COMMIT;
