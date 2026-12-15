"""Generate the lane F replay fixture from the records model (dev/sessions/records-build/quint/recs.qnt).

Runs `quint run --mbt --out-itf` on the proposed design per scenario in chunks, keeps only the
task/schedule/child/close fields of each state, labels each change with the model event that made it, drops
steps that leave them unchanged, and writes the distinct label sequences with their counts:

    python3 gen_f_traces.py <gen dir with proposed__<scen>.qnt> [traces per scenario] > f_traces.json

The ITF traces are ~1 MB each, so they are deleted chunk by chunk. Model actions are all `step`,
`go` or `fault` (every change goes through `go`), so the event is read off the state diff.
"""
import json, os, subprocess, sys, tempfile

Q = os.environ.get("QUINT_MODELS") or sys.exit("set QUINT_MODELS to the quint-models folder (tools/quinthome, tools/node_modules)")
ENV = dict(os.environ, QUINT_HOME=Q + "/tools/quinthome",
           PATH=os.path.expanduser("~/.nvm/versions/node/v25.9.0/bin") + ":" + Q + "/tools/node_modules/.bin:" + os.environ["PATH"])
FIELDS = ["taskSt", "schedSt", "memFired", "childWant", "child", "ending", "closed"]
SCENS = ["base", "task_dies", "close", "crash_points"]
LABELS = {
    ("taskSt", "none", "running"): "taskStart",
    ("taskSt", "running", "done"): "taskDone",
    ("taskSt", "running", "orphan"): "taskOrphan",   # node crash or task_kill: the process is gone, nothing is written
    ("taskSt", "orphan", "lost"): "reap",
    ("schedSt", "none", "set"): "sched",
    ("schedSt", "set", "fired"): "fire",
    # the session's child (a task request whose parent is the session's run): wanted, running, stopped
    ("childWant", False, True): "childWant",
    ("child", False, True): "childRun",
    ("child", True, False): "childStop",
    # the session closes: ending first (its children stop), then closed
    ("ending", False, True): "closing",
    ("closed", False, True): "closed",
}


def label(a, b):
    """The events that turn state a into b, in FIELDS order (a node restart changes several at once)."""
    diff = [(k, a[k], b[k]) for k in FIELDS if a[k] != b[k]]
    if not diff:
        return []
    if diff == [("memFired", False, True)]:
        return ["fireMem"]   # REQ_FIRST off only: the message went out before the record
    if ("memFired", True, False) in diff:
        return ["markFired"]
    for d in diff:
        if d not in LABELS:
            raise SystemExit("unmapped change %r" % (diff,))
    return [LABELS[d] for d in diff]


def project(path):
    out, prev = [], None
    for st in json.load(open(path))["states"]:
        p = {k: st["s"][k] for k in FIELDS}
        labs = ["init"] if prev is None else label(prev, p)
        if labs:
            out.append({"mbt::actionTaken": "+".join(labs), **p})
        prev = p
    return out


def main():
    gen, per = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 1000
    chunk, seen = 100, {}
    for scen in SCENS:
        model = os.path.join(gen, "proposed__%s.qnt" % scen)
        for seed in range(1, per // chunk + 1):
            with tempfile.TemporaryDirectory() as tmp:
                r = subprocess.run(["quint", "run", "--max-samples=%d" % chunk, "--n-traces=%d" % chunk, "--max-steps=244",
                                    "--seed=%d" % seed, "--mbt", "--out-itf=" + tmp + "/t_{seq}.itf.json", model],
                                   cwd=gen, env=ENV, capture_output=True, text=True)
                files = sorted(os.listdir(tmp))
                if r.returncode != 0 or len(files) != chunk:
                    raise SystemExit("%s seed %d: rc %d, %d traces\n%s" % (scen, seed, r.returncode, len(files), r.stdout[-2000:]))
                for f in files:
                    key = json.dumps(project(os.path.join(tmp, f)))
                    e = seen.setdefault((scen, key), 0)
                    seen[(scen, key)] = e + 1
        print("%s done" % scen, file=sys.stderr)
    traces = [{"scenario": s, "count": n, "states": json.loads(k)} for (s, k), n in sorted(seen.items())]
    json.dump({"per_scenario": per, "traces": traces}, sys.stdout, indent=None)


if __name__ == "__main__":
    main()
