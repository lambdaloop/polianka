#!/usr/bin/env python3
"""Where does each worktree stand on landing? One row per worktree, git-derived, read-only.

    scripts/lands.py [--repo DIR] [--json]

State per worktree (branch polianka/wt/...):
  landed    the branch tip is on main already
  stamped   gate PASS stamp names the tip and the tip fast-forwards main: ready to merge
  STALE     gate PASS stamp names the tip, but main moved: not a fast-forward (the broker rebases and re-gates,
            or sends the session one message; the manager hears of it after the nudge deadline)
  red       the gate stamp says FAIL for the tip
  old stamp the stamp names an older commit than the tip (committed after the gate)
  no stamp  no gate stamp (gate not run, or the tree was dirty)
  dirty     uncommitted changes in the tree (no stamp is possible)
Ages: how long ago the stamp was written, and how long ago the tip was committed.
"""
import argparse
import json
import os
import subprocess
import sys
import time


def git(d, *args):
    r = subprocess.run(["git", "-C", d, *args], capture_output=True, text=True)
    return r.returncode, r.stdout.strip()


def age(secs):
    if secs is None:
        return "-"
    secs = max(0, int(secs))
    if secs < 90:
        return f"{secs}s"
    if secs < 5400:
        return f"{secs // 60}m"
    if secs < 172800:
        return f"{secs // 3600}h"
    return f"{secs // 86400}d"


def worktrees(main):
    _, out = git(main, "worktree", "list", "--porcelain")
    for block in out.split("\n\n"):
        row = {}
        for line in block.split("\n"):
            k, _, v = line.partition(" ")
            row[k] = v
        if row.get("branch", "").startswith("refs/heads/polianka/wt/") and os.path.isdir(row.get("worktree", "")):
            yield row["worktree"], row["branch"][len("refs/heads/"):]


def stamp(tree):
    p = os.path.join(tree, "tmp", "gate-stamp.json")
    try:
        with open(p) as f:
            return json.load(f), os.path.getmtime(p)
    except (OSError, ValueError):
        return None, None


def row(main, tree, branch, now):
    _, tip = git(main, "rev-parse", "--verify", "-q", "refs/heads/" + branch)
    _, head = git(main, "rev-parse", "--verify", "-q", "HEAD")
    _, ct = git(main, "log", "-1", "--format=%ct", tip)
    _, dirty = git(tree, "status", "--porcelain", "--untracked-files=no")
    st, mtime = stamp(tree)
    merged = git(main, "merge-base", "--is-ancestor", tip, head)[0] == 0
    ff = git(main, "merge-base", "--is-ancestor", head, tip)[0] == 0
    if merged:
        state = "landed"
    elif dirty:
        state = "dirty"
    elif not st:
        state = "no stamp"
    elif st.get("result") != "PASS":
        state = "red"
    elif st.get("commit") != tip:
        state = "old stamp"
    else:
        state = "stamped" if ff else "STALE"
    return {
        "worktree": os.path.basename(tree),
        "branch": branch,
        "state": state,
        "tip": tip[:10],
        "stamped": (st or {}).get("commit", "")[:10],
        "main": head[:10],
        "stamp_age": age(now - mtime) if mtime else "-",
        "tip_age": age(now - int(ct)) if ct.isdigit() else "-",
    }


def main_checkout(repo):
    rc, common = git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if rc != 0:
        sys.exit("lands: not a git repo: " + repo)
    return os.path.dirname(common)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--repo", default=".")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    main = main_checkout(os.path.abspath(a.repo))
    now = time.time()
    rows = [row(main, t, b, now) for t, b in worktrees(main)]
    if a.json:
        print(json.dumps(rows))
        return
    cols = ["worktree", "state", "tip", "stamped", "main", "stamp_age", "tip_age"]
    w = {c: max(len(c), *(len(r[c]) for r in rows)) if rows else len(c) for c in cols}
    print("  ".join(c.ljust(w[c]) for c in cols))
    for r in rows:
        print("  ".join(r[c].ljust(w[c]) for c in cols))


if __name__ == "__main__":
    main()
