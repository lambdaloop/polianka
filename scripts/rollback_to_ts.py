"""Build a hub.db for the TS (Python) hub from the Elixir core's rollback stream (spec §11 rollback).

    cd ../polianka/hub && pixi run python ../../polianka-elixir/scripts/rollback_to_ts.py \
        ../../polianka-elixir/var/rollback/hub-events.db /path/to/new-hub.db

Creates a NEW file with the hub's own migrations, copies the events, and rebuilds every
projection with the hub's reducers. Refuses to overwrite an existing file: switching the
hub to the result is a separate, manual step.
"""
import os
import sys
import time

from polianka_hub import eventlog
from polianka_hub.db import Database

src, dst = sys.argv[1], sys.argv[2]
if os.path.exists(dst):
    sys.exit(f"{dst} exists; pick a new path")
db = Database(dst, False)
print("schema version", db.migrate())
cols = "id, topic, seq, node, gen, ts, received_at, type, class, takeaway, origin, payload"
db.x("ATTACH DATABASE ? AS rb", (src,))
t = time.time()
with db.tx():
    db.x(f"INSERT OR IGNORE INTO events ({cols}) SELECT {cols} FROM rb.events ORDER BY rowid")
db.x("DETACH DATABASE rb")
n = db.val("SELECT count(*) FROM events")
print(f"copied {n} events in {time.time() - t:.1f}s")
t = time.time()
r = eventlog.rebuild(db)
print(f"rebuilt projections from {r['events']} events in {time.time() - t:.1f}s -> {dst}")
