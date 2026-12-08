#!/usr/bin/env python3
"""Read-only query of a hub database, for a sandboxed session (the live core.db or edge_state.db).

Usage: hub_db_read.py <db> <sql>

The file opens with mode=ro (not immutable: a WAL write committed by the hub is seen), with a 5 s busy
timeout. The authorizer allows SELECT and read-only PRAGMA (`PRAGMA table_info(t)`, not `PRAGMA user_version = 5`)
and refuses every other statement (DELETE, UPDATE, INSERT, ATTACH, DDL): the reason goes to stderr.

Exit: 0 rows printed as JSON {"columns", "rows"}; 2 refused (not a read); 1 any other error (missing db, bad SQL).
"""
import json
import sqlite3
import sys

ALLOWED = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION, sqlite3.SQLITE_RECURSIVE}
# read-only pragmas that take a table or index name (`PRAGMA table_info(t)`), and ones that take none
PRAGMA_WITH_NAME = {"table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list"}
PRAGMA_NO_ARG = {"table_list", "database_list", "page_count", "page_size", "schema_version", "user_version", "collation_list"}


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


def main(argv):
    if len(argv) != 3:
        print("usage: hub_db_read.py <db> <sql>", file=sys.stderr)
        return 1
    db, sql = argv[1], argv[2]
    try:
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
    except sqlite3.Error as e:
        print(f"open {db}: {e}", file=sys.stderr)
        return 1
    con.set_authorizer(authorize)
    try:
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
    print(json.dumps({"columns": cols, "rows": rows}, default=lambda b: b.hex() if isinstance(b, bytes) else str(b)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
