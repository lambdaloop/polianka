#!/usr/bin/env python3
"""Sweep the records-and-reconcilers model: designs (one rule off each) x scenarios, all properties at once.

Usage: python3 run_recs.py [samples] [only-design]
Writes gen/<design>__<scenario>.qnt and results.json, results.md next to this file.
"""
import json, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

D = os.path.dirname(os.path.abspath(__file__))
Q = "/groups/karashchuk/home/karashchukl/projects/pi/jcode/dev/sessions/quint-models"
ENV = dict(os.environ)
ENV["PATH"] = os.path.expanduser("~/.nvm/versions/node/v25.9.0/bin") + ":" + Q + "/tools/node_modules/.bin:" + ENV["PATH"]
ENV["QUINT_HOME"] = Q + "/tools/quinthome"
ENV.pop("LD_LIBRARY_PATH", None)

SAFE = ("CopyFromHome NoDupRows AtMostOnceToModel NeverRefused DraftOnlyOnAccept StatusTruthful DisplayNoHole "
        "SingleDaemon NoKillMidTool StartOnlyLeased NoWrongModelTurn NoBootRefusal NoUnauthorizedRun NoLiliForDeclared "
        "OneInstallEach OneMergeEach OneLive GrantWithinWanted GrantNoLapse CrashLoopBounded OnceEach "
        "CopyIsPrefix NotSentMeansNotSent NoWriteOutsideGrant GrantAppliedByNextCall ChildStopsFirst OneHome OneRunEach "
        "TuiNoHole StaleCardNeverBlocks NoFalseDone").split()
LIVE = ("CopyConverges DisplayCurrent SendsDelivered PageSaysDelivered CfgConverges OneRelease GrantConverges "
        "SessionRuns LandsRecorded NoLostLand RequestsResolve ManagerSeesOutcome CardResolves TuiWorks CloseStopsAll "
        "QuarantineCleared ChildRuns TaskResolves ScheduleFires PruneDone MovedRuns TuiCurrent WatchResolves").split()
PROPS = SAFE + LIVE

RULES = ["ONE_WRITER", "VERSIONED_SEEN", "SEEN_ON_FAIL", "EXPECT", "QUARANTINE", "REQ_FIRST", "ENDING_STATE",
         "PULL_TIMER", "STATIC", "COPY_CHECK", "REQ_RECORDS", "WAKE_RECORD", "SEND_RECORD", "DECLARED",
         "CURSOR_CHECK", "HUB_DURABLE", "GRANT_AT_CALL", "HANDOFF_WAIT", "WATCH_RULES", "NODE_PAGES"]
DESIGNS = {"proposed": {}}
for r in RULES:
    DESIGNS["no_" + r.lower()] = {r: False}
DESIGNS["bug_manager_any"] = {"BUG_MANAGER_ANY": True}
DESIGNS["bug_parent_first"] = {"BUG_PARENT_FIRST": True}
# a rough stand-in for today's design: calls and pushes instead of records, hub-local rows, volatile machine state
DESIGNS["today_approx"] = {r: False for r in ["ONE_WRITER", "VERSIONED_SEEN", "SEEN_ON_FAIL", "QUARANTINE", "PULL_TIMER",
                                              "STATIC", "COPY_CHECK", "REQ_RECORDS", "WAKE_RECORD", "SEND_RECORD",
                                              "DECLARED", "WATCH_RULES", "NODE_PAGES"]}
SCEN = {"base": {}, "lili_away": {"LILI_AWAY": True}, "hub_gone": {"HUB_GONE": True}, "close": {"CLOSE": True},
        "bad_build": {"BAD_BUILD": True}, "move": {"MOVE": True}, "task_dies": {"TASK_DIES": True},
        "crash_points": {"CRASH_POINTS": True}}


def variant(name, flags):
    t = open(os.path.join(D, "recs.qnt")).read()
    for k, v in flags.items():
        val = ("true" if v else "false") if isinstance(v, bool) else v
        t, n = re.subn(r"(pure val %s = )[^/\n]*?(\s*(//|\n))" % k, lambda m: m.group(1) + val + m.group(2), t, count=1)
        assert n == 1, k
    t = t.replace("module recs {", "module %s {" % name, 1)
    os.makedirs(os.path.join(D, "gen"), exist_ok=True)
    p = os.path.join(D, "gen", name + ".qnt")
    open(p, "w").write(t)
    return p


def run(design, scen, samples):
    """Check all properties; on a violation drop the violated ones and re-check the rest, until clean."""
    name = "%s__%s" % (design, scen)
    p = variant(name, {**DESIGNS[design], **SCEN[scen]})
    left, bad, tries = list(PROPS), [], 0
    while left:
        out = subprocess.run(["quint", "run", "--invariants", *left, "--max-samples=%d" % samples, "--max-steps=244",
                              "--seed=1", "--verbosity=2", p], cwd=D, env=ENV, capture_output=True, text=True,
                             timeout=3600)
        txt = out.stdout + out.stderr
        if "[ok]" in txt:
            break
        hit = re.findall(r"\u274c\s+(\w+)", txt)
        if not hit:
            tries += 1
            if tries < 3:   # a crashed quint process (seen under heavy parallel load): run it again
                continue
            bad.append("ERROR: " + txt[-300:].replace("\n", " "))
            break
        bad += hit
        left = [x for x in left if x not in hit]
    return {"design": design, "scen": scen, "ok": not bad, "violated": bad}


def main():
    samples = int(sys.argv[1]) if len(sys.argv) > 1 else 3000
    only = sys.argv[2] if len(sys.argv) > 2 else None
    jobs = [(d, s) for d in DESIGNS for s in SCEN if not only or d == only]
    with ThreadPoolExecutor(int(os.environ.get("JOBS", "48"))) as ex:
        res = list(ex.map(lambda j: run(j[0], j[1], samples), jobs))
        # second pass: only cells that were clean get the larger sample count
        second = int(os.environ.get("SECOND", "0"))
        if second > samples:
            okj = [i for i, r in enumerate(res) if r["ok"]]
            more = list(ex.map(lambda i: run(res[i]["design"], res[i]["scen"], second), okj))
            for i, r in zip(okj, more):
                res[i] = r
        # third pass: a design still clean in every scenario (a silent mutant, or the proposed design) gets a
        # deeper look at THIRD samples, so a rare bug is not missed and the proposed design is checked harder
        third = int(os.environ.get("THIRD", "0"))
        if third > max(samples, second):
            silent = [d for d in DESIGNS if all(r["ok"] for r in res if r["design"] == d)]
            idx = [i for i, r in enumerate(res) if r["design"] in silent]
            more = list(ex.map(lambda i: run(res[i]["design"], res[i]["scen"], third), idx))
            for i, r in zip(idx, more):
                res[i] = r
    json.dump(res, open(os.path.join(D, "results.json"), "w"), indent=1)
    lines = ["| design | " + " | ".join(SCEN) + " |", "|---" * (len(SCEN) + 1) + "|"]
    for d in DESIGNS:
        row = []
        for s in SCEN:
            r = next((r for r in res if r["design"] == d and r["scen"] == s), None)
            row.append("" if r is None else ("ok" if r["ok"] else ", ".join(r["violated"]) or "violation"))
        lines.append("| %s | %s |" % (d, " | ".join(row)))
    open(os.path.join(D, "results.md"), "w").write("\n".join(lines) + "\n")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
