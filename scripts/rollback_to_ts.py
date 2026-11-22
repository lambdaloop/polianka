"""Offline rollback onto a fresh copy of the pre-cutover TS/Python hub database.

Stop both services. Keep each input's SQLite WAL beside its database (do not use
an immutable SQLite URI or copy the main file alone). Run with the TS hub's Python
environment, for example from polianka/hub:

    pixi run python ../../polianka-elixir/scripts/rollback_to_ts.py \
        OLD_HUB_DB STOPPED_CORE_DB NEW_HUB_DB

The script does not switch services or restore core credentials or checkpoints.
Trial transcript entries take precedence at their recorded positions. Baseline-only
entries are retained and shifted forward when needed to resolve ordinal collisions.
Event types without TS reducers are retained in the event log and reported, but
have no TS projection. Keep the original TS data directory, including
its blob store and trash. Pass --core-blobs and --ts-blobs to append verified
blobs directly to an existing TS blob directory. Verified files can remain if a
later step fails, but existing files are never replaced. Alternatively use
--output-blobs instead of --ts-blobs for a separate new overlay. Merge that overlay
without replacing files before using NEW_HUB_DB. Without either destination,
core-only blob rows/files are not restored and are counted explicitly.
"""

import argparse
from contextlib import closing
import hashlib
from itertools import groupby
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile

from polianka_hub import eventlog, reduce
from polianka_hub.db import Database, SCHEMA_VERSION, jdump, jload
from polianka_hub.util import now_iso

EVENT_FIELDS = "id topic seq node gen ts received_at type class takeaway origin payload".split()
TRANSCRIPT_FIELDS = "node entry_id ord ts kind role body".split()
COMMAND_FIELDS = "id topic op args node actor via idem_key created_at queueable durable state gen sent_at error detail result done_at expires_at".split()


class Conflict(ValueError):
    pass


def connect_readonly(path):
    conn = sqlite3.connect(Path(path).resolve(strict=True).as_uri() + "?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    return conn


def imported_payload(kind, payload):
    """The v1 -> v2 import transformations in Polianka.Protocol.Upcast, for identity checks only."""
    if not isinstance(payload, dict):
        return payload
    p = payload.copy()
    if kind == "turn.ended" and isinstance(p.get("tools_used"), dict):
        p["tools_used"] = sorted(p["tools_used"])
    if kind in {"session.paused", "session.resumed"}:
        if "actor" in p and p["actor"] not in ("human", "agent", "hub", "auto"):
            p["actor"] = "auto"
        if p.get("via") not in ("tui", "web", "cli", "pty", "socket", "delegation"):
            p.pop("via", None)
    for event, container, field, kinds in (
        ("ledger.appended", "entry", "links", "result post file url ledger watch ask session commit"),
        ("result.created", "post", "attachments", "image video table plot diff html markdown file link"),
    ):
        if kind == event and isinstance(p.get(container), dict) and isinstance(p[container].get(field), list):
            p[container] = {**p[container], field: [
                {**a, "kind": "file", "orig_kind": a["kind"]}
                if isinstance(a, dict) and "kind" in a and a["kind"] not in kinds.split() else a
                for a in p[container][field]
            ]}
    if kind == "ui.dialog_opened" and "method" in p and p["method"] not in ("select", "confirm", "input", "editor"):
        p.update(method="input", orig_method=p["method"])
    if kind == "guard.decision" and "tool" in p and not isinstance(p["tool"], str):
        p["tool"] = ""
    return p


def merge_events(db, core, stats):
    ctx = reduce.Ctx(db=db, rebuild=True)
    for source in core.execute("SELECT * FROM events ORDER BY rowid"):
        ev = {k: source[k] for k in EVENT_FIELDS}
        ev["seq"] = source["ext_seq"] if ev["origin"] == "ext" else None
        if ev["origin"] == "elixir":
            ev["origin"] = "hub"
        if ev["seq"] is not None and (not isinstance(ev["seq"], int) or ev["seq"] < 1):
            raise Conflict(f"invalid ext_seq for event {ev['id']}")
        old = db.q1("SELECT * FROM events WHERE id=?", (ev["id"],))
        if old is not None:
            # The official importer keeps TS rowids and may upcast those payloads.
            previous = json.loads(old["payload"])
            incoming = json.loads(ev["payload"])
            same_payload = previous == incoming or (
                old["rowid"] == source["rowid"] and source["v"] == 2
                and imported_payload(ev["type"], previous) == incoming
            )
            if not same_payload or any(old[k] != ev[k] for k in EVENT_FIELDS if k != "payload"):
                raise Conflict(f"event ID collision: {ev['id']}")
            stats["existing_events"] += 1
            continue
        try:
            rowid = db.x(
                f"INSERT INTO events ({', '.join(EVENT_FIELDS)}) VALUES ({', '.join('?' for _ in EVENT_FIELDS)})",
                tuple(ev.values()),
            ).lastrowid
        except sqlite3.IntegrityError as error:
            raise Conflict(f"event {ev['id']} at topic={ev['topic']!r} ext_seq={ev['seq']!r}: {error}") from error
        reduce.apply(ctx, eventlog.row_to_ev({**ev, "rowid": rowid}))
        if ctx.counters.get("reduce_errors"):
            failure = db.val("SELECT error FROM reduce_errors WHERE event_rowid=?", (rowid,), "unknown error")
            raise Conflict(f"TS reducer failed for event {ev['id']} ({ev['type']}): {failure}")
        for topic in ctx.dirty_topics:
            reduce.rollup_topic(db, topic)
        ctx.dirty_topics.clear()
        ctx.fan.clear()
        stats["new_events"] += 1
    stats["unknown_event_types"] = {k.split(":", 1)[1]: n for k, n in ctx.counters.items()
                                    if k.startswith("unknown_event_type:")}


def merge_ingest(db):
    # Seed from the baseline cursor, then use the same committed sequence/gap
    # walk as TS rebuild. Never infer delivery from core-local seq or checkpoints.
    db.x("INSERT OR IGNORE INTO topic_ingest(topic) "
         "SELECT DISTINCT topic FROM events WHERE topic IS NOT NULL AND seq IS NOT NULL")
    for row in db.q("SELECT * FROM topic_ingest"):
        topic = row["topic"]
        committed = db.q1("SELECT MAX(seq) AS max_seen, MAX(CASE WHEN origin='ext' THEN received_at END) AS last_at "
                          "FROM events WHERE topic=? AND seq IS NOT NULL", (topic,))
        gaps = jload(row["gaps"], []) or []
        declared = [(g[0], g[1]) for g in gaps if isinstance(g, list) and len(g) >= 2
                    and type(g[0]) is int and type(g[1]) is int]
        high = eventlog._advance(db, topic, row["contiguous_high"], declared)
        last_at = max(filter(None, (row["last_event_at"], committed["last_at"])), default=None)
        db.x("UPDATE topic_ingest SET contiguous_high=?,max_seen=?,last_event_at=? WHERE topic=?",
             (high, max(row["max_seen"], committed["max_seen"] or 0), last_at, topic))


def merge_commands(db, core, stats):
    for row in core.execute("SELECT id,topic,data FROM entities WHERE kind='hub_command' ORDER BY rowid"):
        data = json.loads(row["data"])
        if not isinstance(data, dict) or data.get("id") != row["id"] or not row["topic"]:
            raise Conflict(f"invalid command identity: {row['id']}")
        if any(type(data.get(key)) is not bool for key in ("queueable", "durable")):
            raise Conflict(f"invalid command flags: {row['id']}")
        command = {k: data.get(k) for k in COMMAND_FIELDS}
        command.update(topic=row["topic"], args=jdump(data["args"]), state=data["status"],
                       result=jdump(data["data"]) if data.get("data") is not None else None)
        old = db.q1("SELECT * FROM commands WHERE id=?", (row["id"],))
        if old is not None:
            identity = ("topic", "op", "node", "idem_key", "created_at")
            if any(old[k] != command[k] for k in identity) or json.loads(old["args"]) != data["args"]:
                raise Conflict(f"command ID collision: {row['id']}")
            # Do not make a known terminal TS command replayable again.
            if old["state"] not in ("queued", "sent") and command["state"] in ("queued", "sent"):
                continue
        try:
            db.x(f"INSERT INTO commands ({','.join(COMMAND_FIELDS)}) VALUES ({','.join('?' for _ in COMMAND_FIELDS)}) "
                 f"ON CONFLICT(id) DO UPDATE SET {','.join(f'{k}=excluded.{k}' for k in COMMAND_FIELDS[1:])}",
                 tuple(command[k] for k in COMMAND_FIELDS))
        except sqlite3.IntegrityError as error:
            raise Conflict(f"command {row['id']}: {error}") from error
        stats["updated_commands" if old is not None else "new_commands"] += 1
    stats["unknown_delivery_commands"] = db.x(
        "UPDATE commands SET state='failed',error='cutover_unknown_delivery',detail=NULL,result=NULL,done_at=? "
        "WHERE state='sent' AND queueable=0", (now_iso(),)).rowcount


def merge_transcripts(db, core, stats):
    rows = core.execute("SELECT id,topic,data FROM entities WHERE kind='transcript_entry' ORDER BY topic,rowid")
    for node, entities in groupby(rows, key=lambda row: row["topic"]):
        trial = {}
        occupied = set()
        for row in entities:
            data = json.loads(row["data"])
            eid, ordinal = data["entry_id"], data["ord"]
            if not node or data["node"] != node or not eid or row["id"] != f"{node}/{eid}":
                raise Conflict(f"invalid transcript entity identity: {row['id']}")
            if type(ordinal) is not int or ordinal < 0 or ordinal in occupied:
                raise Conflict(f"invalid or duplicate trial transcript ordinal: {row['id']} at {ordinal}")
            trial[eid] = data
            occupied.add(ordinal)

        baseline = db.q("SELECT * FROM transcript_entries WHERE node=? ORDER BY ord,entry_id", (node,))
        old = {row["entry_id"]: row for row in baseline}
        # Pin every trial ordinal. Give baseline-only entries their earliest free
        # position at or after the old ordinal, preserving their relative order.
        previous = None
        for row in baseline:
            eid, ordinal = row["entry_id"], row["ord"]
            if eid in trial:
                continue
            pos = ordinal if previous is None else max(ordinal, previous + 1)
            while pos in occupied:
                pos += 1
            if pos != ordinal:
                db.x("UPDATE transcript_entries SET ord=? WHERE node=? AND entry_id=?", (pos, node, eid))
                stats["shifted_transcript_entries"] += 1
            previous = pos

        for eid, data in trial.items():
            prior = old.get(eid)
            if prior is not None and all(prior[k] == data[k] for k in TRANSCRIPT_FIELDS if k != "body") \
                    and json.loads(prior["body"]) == data["body"]:
                continue
            db.x("INSERT INTO transcript_entries(node,entry_id,ord,ts,kind,role,body) VALUES(?,?,?,?,?,?,?) "
                 "ON CONFLICT(node,entry_id) DO UPDATE SET "
                 "ord=excluded.ord,ts=excluded.ts,kind=excluded.kind,role=excluded.role,body=excluded.body",
                 tuple(data[k] if k != "body" else jdump(data[k]) for k in TRANSCRIPT_FIELDS))
            stats["new_transcript_entries" if prior is None else "updated_transcript_entries"] += 1
    # Preserve TS transcript cursors: the overlay does not attest that a mirror is complete.


def verify_blob(path, sha, size):
    if path.is_symlink() or not path.is_file():
        raise Conflict(f"not a regular blob file: {path}")
    with path.open("rb") as f:
        if os.fstat(f.fileno()).st_size != size or hashlib.file_digest(f, "sha256").hexdigest() != sha:
            raise Conflict(f"decoded blob size/hash mismatch: {sha}")


def copy_blob(src, dst, row):
    sha, size = row["sha256"], row["bytes"]
    if dst.exists() or dst.is_symlink():
        verify_blob(dst, sha, size)
        return
    if src.stat().st_size != row["stored_bytes"]:
        raise Conflict(f"stored blob size mismatch: {sha}")
    with tempfile.NamedTemporaryFile(prefix=".rollback-", dir=dst.parent) as staged:
        subprocess.run(["zstd", "-qdc", "--", str(src)], stdout=staged, check=True)
        os.fsync(staged.fileno())
        verify_blob(Path(staged.name), sha, size)
        try:
            os.link(staged.name, dst)
        except FileExistsError:
            verify_blob(dst, sha, size)


def merge_blobs(db, core, stats, source_dir, output_dir, *, direct=False):
    for row in core.execute("SELECT * FROM blobs ORDER BY rowid"):
        sha = row["sha256"]
        if not isinstance(sha, str) or re.fullmatch(r"[0-9a-f]{64}", sha) is None:
            raise Conflict(f"invalid blob hash: {sha!r}")
        old = db.q1("SELECT bytes,state FROM blobs WHERE sha256=?", (sha,))
        if old is not None:
            if old["bytes"] != row["bytes"]:
                raise Conflict(f"blob size collision: {sha}")
            if old["state"] == "complete" and not direct:
                stats["existing_blobs"] += 1
                continue
        if output_dir is None:
            stats["omitted_blobs"] += 1
            continue
        src = source_dir / sha[:2] / sha[2:]
        dst = output_dir / sha[:2] / sha[2:4] / sha
        for directory in (dst.parent.parent, dst.parent):
            if directory.is_symlink():
                raise Conflict(f"symlink in TS blob path: {directory}")
            directory.mkdir(exist_ok=True)
        copy_blob(src, dst, row)
        if old is not None and old["state"] == "complete":
            stats["existing_blobs"] += 1
            continue
        db.x("INSERT INTO blobs(sha256,bytes,mime,state,received,origin,created_at,completed_at) "
             "VALUES(?,?,?,'complete',?,?,?,?) ON CONFLICT(sha256) DO UPDATE SET "
             "state='complete',received=excluded.received,completed_at=excluded.completed_at",
             (sha, row["bytes"], row["mime"], row["bytes"], row["origin"], row["created_at"], row["created_at"]))
        stats["new_blobs"] += 1


def rollback(ts_path, core_path, output, *, core_blobs=None, output_blobs=None, ts_blobs=None):
    output = Path(output).absolute()
    for suffix in ("", "-wal", "-shm", "-journal"):
        candidate = output.with_name(output.name + suffix)
        if candidate.exists() or candidate.is_symlink():
            raise FileExistsError(f"output or SQLite sidecar already exists: {candidate}")
    if (output_blobs and ts_blobs) or bool(core_blobs) != bool(output_blobs or ts_blobs):
        raise ValueError("--core-blobs requires exactly one of --output-blobs or --ts-blobs")
    if core_blobs:
        core_blobs = Path(core_blobs).resolve(strict=True)
        if not core_blobs.is_dir():
            raise NotADirectoryError(core_blobs)
        if output_blobs:
            output_blobs = Path(output_blobs).absolute()
        else:
            ts_blobs = Path(ts_blobs).resolve(strict=True)
            if not ts_blobs.is_dir():
                raise NotADirectoryError(ts_blobs)
            if ts_blobs == core_blobs or ts_blobs.is_relative_to(core_blobs):
                raise ValueError("TS blob destination must not be inside the core blob source")
    stats = dict(existing_events=0, new_events=0, new_transcript_entries=0,
                 updated_transcript_entries=0, shifted_transcript_entries=0,
                 existing_blobs=0, new_blobs=0, omitted_blobs=0, new_commands=0, updated_commands=0)
    overlay_created = False
    try:
        with tempfile.TemporaryDirectory(prefix=".ts-rollback-", dir=output.parent) as tmp:
            staged = Path(tmp) / "hub.db"
            with closing(connect_readonly(ts_path)) as ts, closing(sqlite3.connect(staged)) as dst:
                ts.backup(dst)
            staged.chmod(0o600)
            if output_blobs is not None:
                output_blobs.mkdir(mode=0o700)
                overlay_created = True
            db = Database(staged, network_fs=True)
            with closing(db.conn), closing(connect_readonly(core_path)) as core:
                # Do not rebuild, initialize, or migrate a different schema under the operator's feet.
                if db.meta_get("schema_version") != str(SCHEMA_VERSION):
                    raise ValueError(f"TS schema mismatch: run with the TS hub version matching the baseline database "
                                     f"(this environment expects {SCHEMA_VERSION})")
                core.execute("BEGIN")
                with db.tx():
                    merge_events(db, core, stats)
                    merge_ingest(db)
                    merge_commands(db, core, stats)
                    merge_transcripts(db, core, stats)
                    merge_blobs(db, core, stats, core_blobs, output_blobs or ts_blobs, direct=ts_blobs is not None)
            os.link(staged, output)  # publish only after success, atomically and without replacement
    except BaseException:
        if overlay_created:
            shutil.rmtree(output_blobs)
        raise
    return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("ts_hub_db", type=Path)
    parser.add_argument("stopped_core_db", type=Path)
    parser.add_argument("output_hub_db", type=Path)
    parser.add_argument("--core-blobs", type=Path)
    destinations = parser.add_mutually_exclusive_group()
    destinations.add_argument("--output-blobs", type=Path)
    destinations.add_argument("--ts-blobs", type=Path)
    args = parser.parse_args()
    try:
        stats = rollback(args.ts_hub_db, args.stopped_core_db, args.output_hub_db,
                         core_blobs=args.core_blobs, output_blobs=args.output_blobs, ts_blobs=args.ts_blobs)
    except (OSError, ValueError, KeyError, sqlite3.Error, subprocess.CalledProcessError) as error:
        parser.exit(1, f"rollback failed: {error}\n")
    print(json.dumps(stats, sort_keys=True))
    if stats["omitted_blobs"]:
        print("Core-only blobs were not restored. Rerun with --core-blobs and --ts-blobs or --output-blobs if needed.")
    if args.output_blobs is not None:
        print(f"Merge the overlay {args.output_blobs} into the original TS blob store before switching.")


if __name__ == "__main__":
    main()
