#!/usr/bin/env python3
"""Read-only query of a hub database, for a sandboxed session (the live core.db or edge_state.db).

Usage: hub_db_read.py [--snapshot] <db> <sql>

The hub keeps its dbs in WAL mode, and a sandboxed session cannot write the -shm file, so a plain
read-only open fails with "database is locked". Then the helper copies the db and its -wal into a
private temp dir and reads the copy, so rows still in the WAL are seen. --snapshot always reads a copy.
Output says "source": "live" or "snapshot".

Snapshot consistency: the db is copied first, then the -wal. The WAL header salt is read before and after
the copy; when it changed, the hub reset its WAL during the copy and the copy is retried (3 tries). A
checkpoint keeps its frames in the WAL until a reset, so the WAL copy holds the page images for every page
the db copy may have changed. The snapshot is the state at the time the WAL was copied, not a locked point.
The copy takes time in proportion to the db size (core.db is about 3.6 GB) and is refused when the temp dir
has less free space than the copy plus 1 GiB.

The authorizer allows SELECT and read-only PRAGMA (`PRAGMA table_info(t)`, not `PRAGMA user_version = 5`)
and refuses every other statement (DELETE, UPDATE, INSERT, ATTACH, DDL): the reason goes to stderr.

Exit: 0 rows printed as JSON {"source", "columns", "rows"}; 2 refused (not a read); 1 any other error
(missing db, bad SQL, snapshot refused).
"""
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile

ALLOWED = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION, sqlite3.SQLITE_RECURSIVE}
# read-only pragmas that take a table or index name (`PRAGMA table_info(t)`), and ones that take none
PRAGMA_WITH_NAME = {"table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list"}
PRAGMA_NO_ARG = {"table_list", "database_list", "page_count", "page_size", "schema_version", "user_version", "collation_list"}
LOCKED_MARKERS = ("database is locked", "unable to open database file")
# a statement must start with one of these: sqlite rejects some writes (DELETE FROM sqlite_master) before the authorizer runs
READ_LEADS = {"select", "with", "values", "pragma"}
SNAPSHOT_FREE_MARGIN = 1 << 30
SNAPSHOT_TRIES = 3


class SnapshotError(Exception):
    pass


def authorize(action, arg1, arg2, dbname, source):
    if action in ALLOWED:
        return sqlite3.SQLITE_OK
    if action == sqlite3.SQLITE_PRAGMA:
        name = (arg1 or "").lower()
        # a set (`PRAGMA user_version = 5`, `PRAGMA user_version(5)`) is a write: refused
        if (name in PRAGMA_WITH_NAME) or (name in PRAGMA_NO_ARG and arg2 is None):
            return sqlite3.SQLITE_OK
    authorize.denied = action
    return sqlite3.SQLITE_DENY


def wal_salt(path):
    """The 8-byte salt from the WAL header (bytes 16-23), or None when there is no WAL file."""
    try:
        with open(path, "rb") as f:
            return f.read(32)[16:24]
    except OSError:
        return None


def snapshot(db):
    """Copy db, then its -wal, into a new temp dir. Returns (temp dir, copy path)."""
    wal = db + "-wal"
    need = os.path.getsize(db) + (os.path.getsize(wal) if os.path.exists(wal) else 0)
    tmp_root = tempfile.gettempdir()
    free = shutil.disk_usage(tmp_root).free
    if free < need + SNAPSHOT_FREE_MARGIN:
        raise SnapshotError(f"snapshot needs {need} bytes plus 1 GiB free in {tmp_root}; {free} bytes free")
    for _ in range(SNAPSHOT_TRIES):
        before = wal_salt(wal)
        tmp = tempfile.mkdtemp(prefix="hub-db-read-")
        copy = os.path.join(tmp, os.path.basename(db))
        try:
            shutil.copyfile(db, copy)
            if os.path.exists(wal):
                shutil.copyfile(wal, copy + "-wal")
        except OSError:
            shutil.rmtree(tmp, ignore_errors=True)
            raise
        if wal_salt(wal) == before:
            return tmp, copy
        shutil.rmtree(tmp, ignore_errors=True)
    raise SnapshotError(f"the hub reset its WAL during the copy in all {SNAPSHOT_TRIES} tries: retry")


def open_db(db, force_snapshot):
    """Returns (connection, source, temp dir to remove or None)."""
    if not force_snapshot:
        con = None
        try:
            con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=1)
            con.execute("SELECT count(*) FROM sqlite_master").fetchone()
            return con, "live", None
        except sqlite3.Error as e:
            if con is not None:
                con.close()
            if not any(marker in str(e) for marker in LOCKED_MARKERS):
                raise
    tmp, copy = snapshot(db)
    return sqlite3.connect(f"file:{copy}?mode=rw", uri=True, timeout=5), "snapshot", tmp


def cleanup(tmp):
    if tmp:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv):
    args = argv[1:]
    force = bool(args) and args[0] == "--snapshot"
    if force:
        args = args[1:]
    if len(args) != 2:
        print("usage: hub_db_read.py [--snapshot] <db> <sql>", file=sys.stderr)
        return 1
    db, sql = args
    match = re.match(r"\s*\(*\s*([A-Za-z]+)", sql)
    lead = match.group(1).lower() if match else ""
    if lead not in READ_LEADS:
        print(f"refused: only SELECT and read-only PRAGMA run here (statement starts with {lead or 'nothing'})", file=sys.stderr)
        return 2
    if not os.path.exists(db):
        print(f"open {db}: no such database (not created)", file=sys.stderr)
        return 1
    try:
        con, source, tmp = open_db(db, force)
    except (sqlite3.Error, SnapshotError) as e:
        print(f"open {db}: {e}", file=sys.stderr)
        return 1
    try:
        con.set_authorizer(authorize)
        cur = con.execute(sql)
        cols = [d[0] for d in cur.description or []]
        rows = cur.fetchall()
    except sqlite3.Error as e:
        if getattr(authorize, "denied", None) is not None:
            print(f"refused: only SELECT and read-only PRAGMA run here (statement action {authorize.denied})", file=sys.stderr)
            return 2
        print(f"query failed: {e}", file=sys.stderr)
        return 1
    finally:
        con.close()
        cleanup(tmp)
    out = {"source": source, "columns": cols, "rows": rows}
    print(json.dumps(out, default=lambda b: b.hex() if isinstance(b, bytes) else str(b)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
