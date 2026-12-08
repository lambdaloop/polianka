#!/usr/bin/env python3
"""Repair the core event log for topic t_01M7XDFDD2KVA2AVE6Y65G7JGF (chat-load-fast stall).

Step 1: VACUUM INTO a backup copy of core.db (refuses to overwrite an existing file) and check it.
Step 2: in ONE transaction, rename the 25 hub command-log rows whose id clashes with a node copy:
        cmd-<id> -> cmdh-<id>. Refuses to commit unless exactly 25 rows (or 0 on a re-run) changed.
Idempotent: a re-run changes 0 rows. Prints before/after counts as JSON.
Usage: repair_core_cmd_ids.py [core_db] [backup_path]
Run as a hub_run_approved argv: [python3, repair_core_cmd_ids.py, <core.db>, <a new backup path>]; the
backup path must not exist yet (the script refuses to overwrite one).
"""
import json, os, sqlite3, sys

CORE = sys.argv[1] if len(sys.argv) > 1 else "/nvme1/karashchukl/polianka-data/core.db"
BK = sys.argv[2] if len(sys.argv) > 2 else "/nvme1/karashchukl/polianka-data/backups/core-pre-cmdh-20261208T2250Z.db"
TOPIC = "t_01M7XDFDD2KVA2AVE6Y65G7JGF"
CMD = "_cmd:t:" + TOPIC
IDS = ['cmd-topic:c_1702e431ac750d98', 'cmd-topic:c_80ed0cbeea062c8b', 'cmd-topic:c_0d2fca6c4b4b62a5', 'cmd-topic:c_914f0c2dd04e21cd', 'cmd-topic:c_44cbde171c1c544f', 'cmd-topic:c_599d38fe282e59a6', 'cmd-topic:c_2b03182e92adea56', 'cmd-topic:c_7b1597536e36ac39', 'cmd-topic:c_f19a4982bf383d20', 'cmd-topic:c_da730e651ff39bf7', 'cmd-topic:c_4330f6119b4247df', 'cmd-topic:c_2e26d41c9da65f81', 'cmd-topic:c_4874fef8454f38d7', 'cmd-topic:c_bace57acabe87f90', 'cmd-topic:c_48703ddda414e059', 'cmd-topic:c_4c9dfa21ca41d206', 'cmd-topic:c_8b48cfc501f2defc', 'cmd-topic:c_f5a7f5b80f3ef491', 'cmd-topic:c_d3c33b6274f9ba0a', 'cmd-topic:c_04273d5c7e444540', 'cmd-topic:c_3cd6650b7a7e7ac7', 'cmd-topic:c_15b5af4b19cb1800', 'cmd-topic:c_5d968556e0b37f19', 'cmd-topic:c_66380edc1e3d98f5', 'cmd-topic:c_db908f52b0b6f67e']
INL = ",".join("'" + i + "'" for i in IDS)


def counts(c):
    q = lambda s: c.execute(s).fetchone()[0]
    return {
        "topic_rows": q("select count(*) from events where topic='%s'" % TOPIC),
        "topic_max_seq": q("select max(seq) from events where topic='%s'" % TOPIC),
        "cmd_rows": q("select count(*) from events where topic='%s'" % CMD),
        "clash_rows": q("select count(*) from events where topic='%s' and id in (%s)" % (CMD, INL)),
        "cmdh_rows": q("select count(*) from events where id >= 'cmdh-' and id < 'cmdh.'"),
    }


if os.path.exists(BK):
    sys.exit("refuse: backup already exists: " + BK)
src = sqlite3.connect(CORE, timeout=120)
before = counts(src)
print(json.dumps({"before": before}), flush=True)
src.execute("VACUUM INTO '%s'" % BK)
src.close()
bk = sqlite3.connect("file:%s?mode=ro" % BK, uri=True)
qc = bk.execute("pragma quick_check").fetchone()[0]
bk_counts = counts(bk)
bk.close()
print(json.dumps({"backup": BK, "quick_check": qc, "backup_counts": bk_counts}), flush=True)
if qc != "ok" or bk_counts["topic_max_seq"] < before["topic_max_seq"]:
    sys.exit("refuse: backup check failed, no repair done")

c = sqlite3.connect(CORE, timeout=120, isolation_level=None)
import time
t0 = time.time()
c.execute("BEGIN IMMEDIATE")
try:
    pre = counts(c)
    n = c.execute("UPDATE events SET id = 'cmdh-' || substr(id, 5) WHERE topic = '%s' AND id IN (%s)" % (CMD, INL)).rowcount
    if n not in (0, len(IDS)):
        c.execute("ROLLBACK")
        sys.exit("rollback: %d rows changed, expected 0 or %d" % (n, len(IDS)))
    post = counts(c)
    if post["clash_rows"] != 0 or post["topic_rows"] != pre["topic_rows"] or post["cmd_rows"] != pre["cmd_rows"]:
        c.execute("ROLLBACK")
        sys.exit("rollback: post-check failed %s" % json.dumps(post))
    c.execute("COMMIT")
except Exception:
    c.execute("ROLLBACK")
    raise
print(json.dumps({"changed": n, "tx_ms": round((time.time() - t0) * 1000), "before_tx": pre, "after": post}), flush=True)
