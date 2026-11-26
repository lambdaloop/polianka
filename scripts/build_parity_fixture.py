#!/usr/bin/env python3
"""Build test/fixtures/parity/core_small.db from a COPY of core.db (never the live file).

    python scripts/build_parity_fixture.py COPY.db [OUT.db] [--per-topic 1200]

Takes the first N events of every topic (a prefix keeps seq continuous, so every fold stays valid), keeps the
topics' ids, types, classes, origins and payload shapes, and scrubs the text: a string survives only if it is an
enumeration-like word (lowercase letters, dots, underscores), a timestamp, or a ULID id (renumbered through a fixed
hash so no real id is committed). Everything else becomes x's of the same length. Entities, blobs, meta and the
lease are not copied. The COPY is opened read-only and immutable, then copied to a temp file that is edited and
VACUUMed INTO the output.
"""
import hashlib, json, os, re, shutil, sqlite3, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from payload_text import payload_text  # payloads over 1 KB are zstd frames since step 22

ULID = re.compile(r"\b([a-z]+)_([0-9A-HJKMNP-TV-Z]{26})\b")
TS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$")
WORD = re.compile(r"^[a-z][a-z_.]{0,31}$")
B32 = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
_ids = {}


def fake(m):
    k = m.group(0)
    if k not in _ids:
        h = hashlib.sha1(("pe-fixture-" + k).encode()).digest()
        _ids[k] = m.group(1) + "_" + "".join(B32[b % 32] for b in h[:26])
    return _ids[k]


def scrub_str(s):
    if s is None:
        return None
    if ULID.fullmatch(s):
        return ULID.sub(fake, s)
    if TS.match(s) or WORD.match(s) or s == "":
        return s
    if re.fullmatch(r"[A-Z0-9]", s):
        return s
    return "x" * len(s)


def scrub(v):
    if isinstance(v, str):
        return scrub_str(v)
    if isinstance(v, list):
        return [scrub(x) for x in v]
    if isinstance(v, dict):
        return {k: scrub(x) for k, x in v.items()}
    return v


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    per = 1200
    if "--per-topic" in sys.argv:
        per = int(sys.argv[sys.argv.index("--per-topic") + 1])
        args = [a for a in args if a != str(per)]
    src = args[0]
    out = args[1] if len(args) > 1 else os.path.join(os.path.dirname(__file__), "..", "test", "fixtures", "parity", "core_small.db")
    tmp = tempfile.mkdtemp(prefix="pe-fixture-")
    work = os.path.join(tmp, "work.db")
    ro = sqlite3.connect("file:%s?mode=ro&immutable=1" % src, uri=True)
    ro.execute("vacuum into ?", (work,))
    ro.close()
    db = sqlite3.connect(work)
    db.execute("delete from events where seq > ?", (per,))
    for t in ("entities", "blobs", "checkpoints", "meta", "lease"):
        db.execute("delete from " + t)
    rows = db.execute("select rowid, id, topic, node, gen, takeaway, payload from events").fetchall()
    # renumber rowids from 1 so the file does not betray how much was cut
    db.execute("pragma foreign_keys=off")
    new = []
    for i, (rid, id_, topic, node, gen, take, payload) in enumerate(sorted(rows), 1):
        pj = json.dumps(scrub(json.loads(payload_text(payload))), separators=(",", ":"), sort_keys=True)
        new.append((i, ULID.sub(fake, id_), ULID.sub(fake, topic), ULID.sub(fake, node) if node else node,
                    ULID.sub(fake, gen) if gen else gen, scrub_str(take), pj, rid))
    for n in new:
        db.execute("update events set rowid=?, id=?, topic=?, node=?, gen=?, takeaway=?, payload=? where rowid=?", (-n[0],) + n[1:7] + (n[7],))
    db.execute("update events set rowid = -rowid")
    if any(r[1] == "enc" for r in db.execute("pragma table_info(events)")):
        db.execute("update events set enc = NULL")  # every payload was rewritten as plain JSON text above
    db.commit()
    db.execute("vacuum")
    db.close()
    if os.path.exists(out):
        os.remove(out)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    c = sqlite3.connect(work)
    c.execute("vacuum into ?", (os.path.abspath(out),))
    n = c.execute("select count(*), count(distinct topic) from events").fetchone()
    c.close()
    shutil.rmtree(tmp)
    chk = sqlite3.connect(out)
    assert chk.execute("pragma integrity_check").fetchone()[0] == "ok"
    print("wrote %s: %d events, %d topics, %d bytes" % (out, n[0], n[1], os.path.getsize(out)))


main()
