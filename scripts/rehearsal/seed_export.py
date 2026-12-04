#!/usr/bin/env python3
"""Export a topic's history from a seed core.db (read-only) as JSONL for seed.exs.

    seed_export.py SEED_DB SRC_TOPIC OUT.jsonl [--stamp S] [--all-types]

The seed database is opened with `mode=ro`; never point this at var/trial-*/core.db.
Every session/ask/proposal/post/result/watch id is remapped (deterministically from
--stamp) so the copy never shares a node id with the live source topic, and the source
topic id and its root session become the placeholders __TOPIC__ and __MANAGER__
(seed.exs puts the new topic id and manager id in).
Live-state events (status ticks, hello/offline, presence, sandbox, snapshots) are
skipped by default; open asks and sessions that never ended are left out so the copy
shows no stale cards or ghost live sessions. Original timestamps are kept.
"""
import argparse
import contextlib
import hashlib
import json
import re
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from payload_text import payload_text  # payloads over 1 KB are zstd frames since step 22

HISTORY = {
    "input.received", "input.delivered", "turn.ended", "turn.error", "post.created",
    "ledger.appended", "result.created", "ask.created", "ask.answered", "ask.cancelled",
    "session.spawned", "session.completed", "session.stopped", "session.reported",
    "report.updated", "dev.committed", "intent.recorded", "intent.completed",
    "proposal.created", "session.proposed", "session.proposal_resolved", "session.proposal_revised",
}
ID_KEYS = {"id", "session", "node", "parent", "ask", "proposal", "post", "result", "watch", "root_session", "asker", "target"}
ID_RE = re.compile(r"^[a-z]{1,4}_[0-9A-Za-z_]{6,}$")
TOPIC = "__TOPIC__"
MANAGER = "__MANAGER__"


@contextlib.contextmanager
def connect_ro(path):
    p = Path(path).resolve(strict=True)
    if re.search(r"/var/trial-[^/]*/", str(p)):
        sys.exit(f"refusing to open a trial database: {p}")
    conn = sqlite3.connect(p.as_uri() + "?mode=ro", uri=True)
    try:
        conn.row_factory = sqlite3.Row
        yield conn
    finally:
        conn.close()


def collect_ids(v, acc, key=None):
    if isinstance(v, dict):
        for k, x in v.items():
            collect_ids(x, acc, k)
    elif isinstance(v, list):
        for x in v:
            collect_ids(x, acc, key)
    elif isinstance(v, str) and key in ID_KEYS and ID_RE.match(v):
        acc.add(v)


def remap(v, ids, src):
    if isinstance(v, dict):
        return {k: remap(x, ids, src) for k, x in v.items()}
    if isinstance(v, list):
        return [remap(x, ids, src) for x in v]
    if isinstance(v, str):
        if v == src:
            return TOPIC
        return ids.get(v, v)
    return v


def new_id(old, stamp):
    prefix = old.split("_", 1)[0]
    return f"{prefix}_rh{hashlib.sha256(f'{stamp}:{old}'.encode()).hexdigest()[:14]}"


def export(seed_db, src, stamp, all_types=False):
    with connect_ro(seed_db) as conn:
        rows = conn.execute("SELECT * FROM events WHERE topic=? ORDER BY rowid", (src,)).fetchall()
    roots = {json.loads(payload_text(r["payload"])).get("topic", {}).get("root_session") for r in rows if r["type"] == "topic.hello"} - {None}
    evs = [dict(r) | {"payload": json.loads(payload_text(r["payload"]))} for r in rows]
    if not all_types:
        evs = [e for e in evs if e["type"] in HISTORY]
    ended = {e["payload"].get("ask", {}).get("id") if isinstance(e["payload"].get("ask"), dict) else e["payload"].get("ask")
             for e in evs if e["type"] in ("ask.answered", "ask.cancelled")}
    ended |= {e["payload"].get("id") for e in evs if e["type"] in ("ask.answered", "ask.cancelled")}
    done = {e["node"] for e in evs if e["type"] in ("session.completed", "session.stopped")}

    def keep(e):
        if all_types:
            return True
        p = e["payload"]
        if e["type"] == "ask.created":
            a = p.get("ask") if isinstance(p.get("ask"), dict) else p
            return a.get("id") in ended
        if e["type"] == "session.spawned":
            s = p.get("session") or {}
            return (s.get("id") or e["node"]) in done
        return True

    evs = [e for e in evs if keep(e)]
    ids = set()
    for e in evs:
        if e["node"] and ID_RE.match(e["node"]):
            ids.add(e["node"])
        collect_ids(e["payload"], ids)
    ids.discard(src)
    mapping = {i: MANAGER if i in roots else new_id(i, stamp) for i in sorted(ids)}
    out = []
    for e in evs:
        o = {"type": e["type"], "node": mapping.get(e["node"], e["node"]), "ts": e["ts"],
             "payload": remap(e["payload"], mapping, src)}
        if e["takeaway"]:
            o["takeaway"] = e["takeaway"]
        out.append(o)
    return out, mapping


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("seed_db")
    ap.add_argument("src_topic")
    ap.add_argument("out")
    ap.add_argument("--stamp", default="rh")
    ap.add_argument("--all-types", action="store_true")
    a = ap.parse_args(argv)
    evs, mapping = export(a.seed_db, a.src_topic, a.stamp, a.all_types)
    with open(a.out, "w") as f:
        for e in evs:
            f.write(json.dumps(e, separators=(",", ":")) + "\n")
    Path(a.out + ".ids.json").write_text(json.dumps(mapping, indent=1))
    print(f"{len(evs)} events, {len(mapping)} ids remapped -> {a.out}")


if __name__ == "__main__":
    main()
