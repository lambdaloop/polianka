#!/usr/bin/env python3
"""Ask census: count Lili-facing cards and dry-run them under the fewer-asks rules.

Reads a core.db COPY read-only (sqlite `mode=ro`). Never point it at the live
/nvme1/karashchukl/polianka-data/core.db: copy a backup snapshot first, e.g.

    cp /nvme1/karashchukl/polianka-data/backups/<latest>.db var/census.db
    python3 scripts/ask_census.py var/census.db --topic t_01... --hours 24

Default db: var/l1a_import/core.db (seed copy). The window ends at the newest
event in the db (or --until ISO), so an old seed still gives a 24 h census.

Per card the dry run says where it would go under the new rules:
  lili    irreversible (publish, upload, data_delete, gated action without a grant,
          network/jobs widening, writes outside the project roots)
  auto    start/request whose writes are all inside the topic's project roots
          (+ .git with commit, + dev/worktrees, var/worktrees)
  manager everything else (build specs, granted actions, questions)
The classification mirrors lib/polianka/project_roots.ex + starts.ex approximately:
the template of a start is not recorded, so `widened` from the card stands in for it.
"""
import argparse, collections, json, os, sqlite3, sys
from datetime import datetime, timedelta

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from payload_text import payload_text  # payloads over 1 KB are zstd frames since step 22

IRREVERSIBLE = {"publish", "upload", "data_delete"}


def iso(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def inside(path, roots, folder):
    if not path:
        return True
    p = path.rstrip("*").rstrip("/") if path.endswith("**") else path
    if not os.path.isabs(p):
        if p.startswith(".."):
            return False
        return bool(folder) or bool(roots)  # relative paths resolve under the topic folder
    for r in list(roots) + ([folder] if folder else []):
        r = r.rstrip("/")
        if p == r or p.startswith(r + "/"):
            return True
    return False


def wt_or_git(path, roots, folder, commit):
    p = path.rstrip("*").rstrip("/")
    for r in list(roots) + ([folder] if folder else []):
        r = r.rstrip("/")
        for sub in ("dev/worktrees", "var/worktrees") + ((".git",) if commit else ()):
            if p == f"{r}/{sub}" or p.startswith(f"{r}/{sub}/"):
                return True
    return p.startswith(("dev/worktrees", "var/worktrees")) or (commit and p.startswith(".git"))


def classify(ask, roots, folder):
    cls = ask.get("irreversible_class")
    acc = ask.get("access") or {}
    op = acc.get("op")
    if cls in IRREVERSIBLE:
        return "lili", cls
    if cls == "action":
        return ("manager", "granted action") if ask.get("grant") else ("lili", "action without a grant")
    if cls == "build_spec":
        return "manager", "build spec"
    if cls == "access" and op in ("start", "request"):
        prop = acc.get("proposed") or acc.get("add") or {}
        cur = acc.get("current") or {}
        commit = bool(prop.get("commit") or cur.get("commit"))
        writes = list(prop.get("write") or []) + list(prop.get("data_write") or [])
        if op == "request":
            writes = [w for w in writes if w not in (cur.get("write") or [])]
        bad = [w for w in writes if not (inside(w, roots, folder) or wt_or_git(w, roots, folder, commit))]
        if bad:
            return "lili", "writes outside roots: " + ", ".join(bad[:3])
        mode = acc.get("mode")
        net = prop.get("network")
        if op == "request" and net and net != cur.get("network") and net != "off":
            return "lili", "network widening"
        if op == "start" and net not in (None, "off") and mode not in ("build", "ops", None) and acc.get("widened"):
            return "lili", "network beyond template"
        if prop.get("jobs") and not cur.get("jobs") and op == "request":
            return "lili", "jobs widening"
        if op == "start" and prop.get("jobs") and acc.get("widened") and mode != "ops":
            return "lili", "jobs beyond template"
        return "auto", f"{op} inside project roots"
    if cls == "access":
        return "manager", f"access {op}"
    return "manager", "question"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("db", nargs="?", default="var/l1a_import/core.db")
    ap.add_argument("--topic", help="topic id (default: all topics)")
    ap.add_argument("--hours", type=float, default=24)
    ap.add_argument("--until", help="window end, ISO (default: newest event)")
    ap.add_argument("--root", action="append", default=[], help="extra approved project root (repeatable): simulate roots the seed predates")
    ap.add_argument("--list", action="store_true", help="print each card")
    a = ap.parse_args()
    if "polianka-data" in os.path.realpath(a.db) and not os.path.realpath(a.db).count("/backups/"):
        sys.exit("refusing to open the live core.db: copy a backup snapshot first")
    c = sqlite3.connect(f"file:{a.db}?mode=ro", uri=True)
    try:
        report(a, c)
    finally:
        c.close()


def report(a, c):
    until = iso(a.until) if a.until else iso(c.execute("select max(received_at) from events").fetchone()[0])
    since = until - timedelta(hours=a.hours)
    sw = lambda s: s.isoformat().replace("+00:00", "Z")

    # project roots + folder per topic (latest wins)
    roots, folder = collections.defaultdict(list), {}
    for t, pl in c.execute("select topic, payload from events where type in ('topic.hello','topic.created','topic.settings_changed') order by rowid"):
        d = json.loads(payload_text(pl) or "{}")
        top = d.get("topic") or {}
        st = top.get("settings") or d.get("settings") or d.get("changes") or {}
        if top.get("folder"):
            folder[t] = top["folder"]
        if "project_roots" in st:
            roots[t] = [r["path"] if isinstance(r, dict) else r for r in st.get("project_roots") or []]

    q = "select topic, received_at, payload from events where type='ask.created' and received_at >= ? and received_at <= ?"
    args = [sw(since), sw(until)]
    if a.topic:
        q += " and topic = ?"
        args.append(a.topic)
    asks = c.execute(q, args).fetchall()
    answers = {}
    for t, pl in c.execute("select type, payload from events where type in ('ask.answered','approval.delegated','ask.cancelled') and received_at >= ?", [sw(since)]):
        d = json.loads(payload_text(pl) or "{}")
        answers[d.get("ask")] = (t, (d.get("actor") or (d.get("answer") or {}).get("actor") or ""))

    by_kind, by_route, reasons = collections.Counter(), collections.Counter(), collections.Counter()
    for t, at, pl in asks:
        ask = json.loads(payload_text(pl))
        kind = ask.get("irreversible_class") or "question"
        op = (ask.get("access") or {}).get("op")
        kind = f"{kind}:{op}" if op else kind
        route, why = classify(ask, roots.get(t, []) + a.root, folder.get(t))
        by_kind[kind] += 1
        by_route[(kind, route)] += 1
        reasons[(route, why)] += 1
        if a.list:
            print(f"{at} {t} {ask['id']} {kind:16} -> {route:7} {why} | {answers.get(ask['id'], ('open', ''))} | {ask.get('takeaway', '')[:80]}")

    print(f"window {sw(since)} .. {sw(until)}  topic={a.topic or 'all'}  cards={len(asks)}")
    print("\ncards by kind (today all reach Lili):")
    for k, n in by_kind.most_common():
        print(f"  {k:20} {n}")
    tot = collections.Counter(r for (_, r), n in by_route.items() for _ in range(n))
    print("\nunder the new rules:", dict(tot))
    for (k, r), n in sorted(by_route.items()):
        print(f"  {k:20} {r:8} {n}")
    print("\nreasons:")
    for (r, w), n in reasons.most_common(15):
        print(f"  {r:8} {n:4}  {w}")


if __name__ == "__main__":
    main()
