#!/usr/bin/env python3
"""Sweep the topic-open model: designs (one guard off each, and today's code) x scenarios, all properties at once.

Usage: python3 run_topic_open.py [samples] [only-design]
Writes gen/to_<design>__<scenario>.qnt and topic_open_results.{json,md} next to this file.
"""
import json, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

D = os.path.dirname(os.path.abspath(__file__))
Q = "/groups/karashchuk/home/karashchukl/projects/pi/jcode/dev/sessions/quint-models"
ENV = dict(os.environ)
ENV["PATH"] = os.path.expanduser("~/.nvm/versions/node/v25.9.0/bin") + ":" + Q + "/tools/node_modules/.bin:" + ENV["PATH"]
ENV["QUINT_HOME"] = Q + "/tools/quinthome"
ENV.pop("LD_LIBRARY_PATH", None)

PROPS = ("NoCreateError NoSecondManager OneNamePerFolder NoMisclassify NoAttachToClosing WaitBounded "
         "AllAnswered ExistingAttaches").split()
GUARDS = ["OWN_TOPIC", "NAME_WAIT", "CLOSING_RETRY", "LAUNCHER_RETRY", "CREATE_LOCK", "CREATE_SERIAL",
          "FINISHED_ANSWER"]
DESIGNS = {"proposed": {}}
for g in GUARDS:
    DESIGNS["no_" + g.lower()] = {g: False}
# the code before this change: name matching on the node, no wait, open while closing goes through, the launcher
# gives up on the first failure, the node refuses a create when a row of its topic exists
DESIGNS["today"] = {g: False for g in GUARDS if g != "CREATE_LOCK"}

SCEN = {
    "live_bug": {},                                              # 03:35Z: paused, renamed, node down
    "ready": {"NODE0": '"ready"', "RENAMED": False},
    "loading": {"NODE0": '"loading"'},
    "starting": {"NODE0": '"starting"'},
    "running": {"MGR0": '"running"', "NODE0": '"ready"'},
    "closing": {"NODE0": '"closing"'},
    "stopping": {"NODE0": '"stopping"'},
    "close_race": {"CLOSES": True},
    "complete": {"MGR0": '"complete"', "EXPECT_ATTACH": False},
    "killed": {"MGR0": '"killed"', "EXPECT_ATTACH": False},
    "released": {"MGR0": '"released"', "EXPECT_ATTACH": False},
    "hub_homed": {"HOME": '"hub"', "HUB_LOADING": True},
    "hub_down": {"HOME": '"hub"', "HUB_DOWN": True, "EXPECT_ATTACH": False},
    "hub_flaky": {"HOME": '"hub"', "HUB_FLAKY": True, "EXPECT_ATTACH": False},
    "node_hub_down": {"HUB_DOWN": True},
    "no_topic": {"EXISTS": False},
    "several_noname": {"SEVERAL": True, "NONAME": True, "EXPECT_ATTACH": False},
    "several_named": {"SEVERAL": True},
    "other_folder": {"FROM_OTHER": True},
    "same_name_other": {"OTHER": True, "FROM_OTHER": True},
    "slow_load": {"LOADK": 90},
}


def variant(name, flags):
    t = open(os.path.join(D, "topic_open.qnt")).read()
    for k, v in flags.items():
        val = ("true" if v else "false") if isinstance(v, bool) else str(v)
        t, n = re.subn(r"(pure val %s = )[^/\n]*?(\s*(//|\n))" % k, lambda m: m.group(1) + val + m.group(2), t, count=1)
        assert n == 1, k
    t = t.replace("module topic_open {", "module %s {" % name, 1)
    os.makedirs(os.path.join(D, "gen"), exist_ok=True)
    p = os.path.join(D, "gen", name + ".qnt")
    open(p, "w").write(t)
    return p


def run(design, scen, samples):
    """Check all properties; on a violation drop the violated ones and re-check the rest, until clean."""
    name = "to_%s__%s" % (design, scen)
    p = variant(name, {**DESIGNS[design], **SCEN[scen]})
    left, bad, tries = list(PROPS), [], 0
    while left:
        out = subprocess.run(["quint", "run", "--invariants", *left, "--max-samples=%d" % samples, "--max-steps=100",
                              "--seed=1", "--verbosity=2", p], cwd=D, env=ENV, capture_output=True, text=True,
                             timeout=3600)
        txt = out.stdout + out.stderr
        if "[ok]" in txt:
            break
        hit = re.findall(r"\u274c\s+(\w+)", txt)
        if not hit:
            tries += 1
            if tries < 3:
                continue
            bad.append("ERROR: " + txt[-300:].replace("\n", " "))
            break
        bad += hit
        left = [x for x in left if x not in hit]
    return {"design": design, "scen": scen, "ok": not bad, "violated": bad}


def main():
    samples = int(sys.argv[1]) if len(sys.argv) > 1 else 2000
    only = sys.argv[2] if len(sys.argv) > 2 else None
    jobs = [(d, s) for d in DESIGNS for s in SCEN if not only or d == only]
    with ThreadPoolExecutor(int(os.environ.get("JOBS", "48"))) as ex:
        res = list(ex.map(lambda j: run(j[0], j[1], samples), jobs))
    json.dump(res, open(os.path.join(D, "topic_open_results.json"), "w"), indent=1)
    lines = ["| scenario | " + " | ".join(DESIGNS) + " |", "|---" * (len(DESIGNS) + 1) + "|"]
    for s in SCEN:
        row = []
        for d in DESIGNS:
            r = next((r for r in res if r["design"] == d and r["scen"] == s), None)
            row.append("" if r is None else ("ok" if r["ok"] else ", ".join(r["violated"]) or "violation"))
        lines.append("| %s | %s |" % (s, " | ".join(row)))
    open(os.path.join(D, "topic_open_results.md"), "w").write("\n".join(lines) + "\n")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
