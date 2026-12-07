#!/usr/bin/env python3
"""Generate the grant replay fixture (test/records/grants/fixtures/grant_traces.json).

Runs `quint run --mbt --out-itf` on the records model (dev/sessions/records-build/quint/gen/proposed__<scen>.qnt,
written by run_recs.py) and keeps, per trace, only the grant-relevant fields of each state (grants, gVer, gVal,
lapses, badWrites, staleDenies) plus a "fault" flag, dropping consecutive states where none of them changed.

Usage: python3 gen_grant_traces.py <quint gen dir> [traces per scenario]
"""
import json, os, subprocess, sys, tempfile

Q = "/groups/karashchuk/home/karashchukl/projects/pi/jcode/dev/sessions/quint-models"
ENV = dict(os.environ)
ENV["PATH"] = os.path.expanduser("~/.nvm/versions/node/v25.9.0/bin") + ":" + Q + "/tools/node_modules/.bin:" + ENV["PATH"]
ENV["QUINT_HOME"] = Q + "/tools/quinthome"
ENV.pop("LD_LIBRARY_PATH", None)
SCEN = ["base", "crash_points", "move", "hub_gone"]
KEEP = ["grants", "gVer", "gVal", "lapses", "badWrites", "staleDenies"]


def num(v):
    return int(v["#bigint"]) if isinstance(v, dict) and "#bigint" in v else v


def compact(path):
    d = json.load(open(path))
    out, last = [], None
    for st in d["states"]:
        s = st["s"]
        row = {k: ([num(x) for x in s[k]] if k == "grants" else num(s[k])) for k in KEEP}
        fault = st.get("mbt::actionTaken") == "fault"
        if row != last or fault:
            out.append(dict(row, fault=fault))
            last = row
    return out


def main():
    gen, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 250
    traces = []
    for scen in SCEN:
        with tempfile.TemporaryDirectory() as tmp:
            for b in range(0, n, 50):
                k = min(50, n - b)
                subprocess.run(["quint", "run", "--mbt", "--n-traces=%d" % k, "--max-samples=%d" % k,
                                "--max-steps=244", "--seed=%d" % (b + 1), "--out-itf=%s/t_{seq}.itf.json" % tmp,
                                os.path.join(gen, "proposed__%s.qnt" % scen)],
                               env=ENV, capture_output=True, text=True, timeout=3600, check=True)
                for i in range(k):
                    p = "%s/t_%d.itf.json" % (tmp, i)
                    traces.append({"scen": scen, "seed": b + 1, "n": i, "states": compact(p)})
                    os.remove(p)
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "grant_traces.json")
    json.dump({"generator": "gen_grant_traces.py", "traces": traces}, open(out, "w"), separators=(",", ":"))
    print(len(traces), os.path.getsize(out))


if __name__ == "__main__":
    main()
