#!/usr/bin/env python3
"""Checklist for the jcode-copy rehearsal (docs/rehearsal-jcode.md).

    checks.py --dry-run [--dir D] [--fault CHECK]     # simulated hub, no node needed
    checks.py --live --dir D [--model M] [--alt-model M] [--non-interactive]

Drives a real-model scenario on the copy topic through the live node's rpc
(scripts/rehearsal/rpc.sh): manager turn on TS, switch to Elixir, manager turn,
hub_spawn with a start card, access request + answer, send/steer/queue, model
switch, host restart mid-turn (pauses for Lili), recovery, deploy action dry run,
switch back to TS. Prints PASS/FAIL per check with evidence and writes
<dir>/result.json. Every wait polls state with a deadline (no fixed sleeps).
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOKEN_RE = re.compile(r"RH-[A-Za-z0-9-]+")


class Fail(Exception):
    pass


# --------------------------------------------------------------------------- backends

class Live:
    """The running node, through rpc.sh. Every call prints one `RH_JSON {...}` line."""

    def __init__(self, proj, slug, rpc=None, timeout_s=120):
        self.proj, self.slug = str(proj), slug
        self.rpc_cmd = rpc or [str(HERE / "rpc.sh")]
        self.timeout_s = timeout_s

    def rpc(self, body):
        expr = ("res = try do\n" + body + "\nrescue e -> %{\"error\" => Exception.message(e)}\n"
                "catch k, v -> %{\"error\" => inspect({k, v})} end\n"
                "IO.puts(\"RH_JSON \" <> JSON.encode!(res))")
        out = subprocess.run(self.rpc_cmd + [expr], capture_output=True, text=True, timeout=self.timeout_s)
        for line in reversed(out.stdout.splitlines()):
            if line.startswith("RH_JSON "):
                return json.loads(line[8:])
        raise Fail(f"rpc gave no result: {out.stdout[-300:]} {out.stderr[-300:]}")

    def _t(self):
        return f'folder = {json.dumps(self.proj)}; slug = {json.dumps(self.slug)}\n'

    def state(self):
        return self.rpc(self._t() + r'''
{:ok, t} = Polianka.Adopt.TsTopic.read(folder, slug)
tid = t.entry["topic_id"]
{:ok, ss} = PoliankaWeb.Read.rows(tid, "sessions")
{:ok, asks} = PoliankaWeb.Read.rows(tid, "asks")
tr = Map.new(ss, fn s ->
  case PoliankaWeb.Read.transcript(s["id"], limit: 60) do
    {:ok, %{entries: es}} -> {s["id"], es}
    _ -> {s["id"], []}
  end
end)
ph = Polianka.Adopt.phase(folder, slug)
flag = try do Polianka.Edge.Runtime.runtime(tid) catch _, _ -> nil end
# the edge flag defaults to "elixir" for topics it never saw (native topics), so a live TS root wins unless adopted
rt = cond do
  ph && ph["phase"] == "adopted" -> "elixir"
  flag == "adopting" -> "adopting"
  t.root_pid -> "ts"
  true -> flag
end
info = case Polianka.Topic.info(tid) do {:ok, i} -> %{"seq" => i.seq, "online" => i.online}; _ -> %{} end
%{"topic" => tid, "manager" => t.root_session || t.entry["root_session_id"], "root_pid" => t.root_pid,
  "root_jsid" => t.root_jsid, "runtime" => rt || "ts", "info" => info, "phase" => ph,
  "sessions" => ss, "asks" => asks, "transcripts" => tr,
  "registry" => Enum.map(t.sessions, &Map.take(&1, [:id, :jsid, :status, :model]))}
''')

    def act(self, call):
        r = self.rpc(self._t() + "{:ok, t} = Polianka.Adopt.TsTopic.read(folder, slug)\ntid = t.entry[\"topic_id\"]\n"
                     f"case {call} do {{:ok, v}} -> %{{\"ok\" => true, \"value\" => inspect(v)}}; :ok -> %{{\"ok\" => true}}; e -> %{{\"ok\" => false, \"error\" => inspect(e)}} end")
        if not r.get("ok"):
            raise Fail(f"{call}: {r.get('error')}")
        return r

    def send(self, nid, text, mode="send"):
        return self.act(f'PoliankaWeb.Actions.send({json.dumps(nid)}, {json.dumps(text)}, mode: :{mode}, topic: tid)')

    def answer(self, aid, option):
        return self.act(f'PoliankaWeb.Actions.answer_ask({json.dumps(aid)}, %{{"option" => {json.dumps(option)}}}, topic: tid)')

    def set_model(self, nid, model):
        return self.act(f'PoliankaWeb.Actions.set_model({json.dumps(nid)}, {json.dumps(model)}, nil, topic: tid)')

    def to_elixir(self):
        return self.act("Polianka.Adopt.to_elixir(folder, slug)")

    def to_ts(self):
        return self.act("Polianka.Adopt.to_ts(folder, slug)")

    def files_containing(self, needle, since=0.0):
        """Action logs mentioning `needle`, written at or after `since` (epoch s), newest first."""
        hits = []
        for p in Path(self.proj).glob("actions/*.log"):
            try:
                if p.stat().st_mtime >= since and needle in p.read_text(errors="replace"):
                    hits.append((p.stat().st_mtime, str(p)))
            except OSError:
                pass
        return [f for _, f in sorted(hits, reverse=True)]

    def health(self):
        try:
            out = subprocess.run(["curl", "-s", "--max-time", "3", "http://127.0.0.1:8442/health"],
                                 capture_output=True, text=True, timeout=10).stdout
            return json.loads(out)
        except Exception:
            return None

    def lili(self, request, interactive, restart_wait_s=1200):
        print("\n=== LILI ACTION NEEDED ===\n" + request + "\n==========================", flush=True)
        if not interactive:
            raise Fail("needs Lili (run without --non-interactive)")
        if sys.stdin.isatty():
            input("Press Enter once done... ")
            return
        # detached run: wait until the node has restarted (uptime dropped) and is healthy again
        h0 = self.health() or {}
        up0 = h0.get("uptime_s", 0)
        t_end = time.monotonic() + restart_wait_s
        print(f"waiting up to {restart_wait_s}s for the node to restart (uptime now {up0}s)", flush=True)
        while time.monotonic() < t_end:
            h = self.health()
            if h and h.get("ok") and h.get("uptime_s", 1 << 30) < up0:
                print(f"node restarted (uptime {h['uptime_s']}s)", flush=True)
                return
            time.sleep(3)
        raise Fail(f"node did not restart within {restart_wait_s}s")


class Dry:
    """A simulated hub: replies echo the RH- tokens in a prompt; asks and switches act like the real
    ones. `fault` names one check whose effect is dropped, so that check must FAIL."""

    def __init__(self, fault=None):
        self.fault = fault
        self.check = None
        self.runtime, self.root_pid, self.ord = "ts", 4242, 0
        self.model = {"s_mgr": "claude/claude-opus-4-5"}
        self.sessions = {"s_mgr": {"id": "s_mgr", "name": "manager", "role": "manager", "status": "idle"}}
        self.transcripts = {"s_mgr": [{"role": "user", "body": "seeded history", "ord": 0}]}
        self.asks, self.logs, self.jsid, self.restarted = [], [], "jsid_mgr", False

    def _entry(self, nid, role, body):
        self.ord += 1
        self.transcripts.setdefault(nid, []).append({"role": role, "body": body, "ord": self.ord})

    def _broken(self):
        return self.fault is not None and self.fault == self.check

    def state(self):
        ss = [dict(s, model=self.model.get(i)) for i, s in self.sessions.items()]
        return {"topic": "t_dry", "manager": "s_mgr", "root_pid": self.root_pid if self.runtime == "ts" else None,
                "root_jsid": self.jsid, "runtime": self.runtime, "info": {"seq": 3306, "online": True}, "phase": None,
                "sessions": ss, "asks": list(self.asks), "transcripts": self.transcripts,
                "registry": [{"id": "s_mgr", "jsid": self.jsid}]}

    def send(self, nid, text, mode="send"):
        self._entry(nid, "user", text)
        if self._broken():
            return {"ok": True}
        toks = TOKEN_RE.findall(text)
        if "hub_spawn" in text:
            self.asks.append({"id": "a_start", "node": nid, "status": "open", "options": [{"id": "start"}, {"id": "cancel"}],
                              "kind": "start", "spawn": {"name": (re.search(r"named (\S+)", text) or [0, "rh-worker"])[1], "tokens": toks}})
            return {"ok": True}
        if "request access" in text.lower():
            self.asks.append({"id": "a_acc", "node": nid, "status": "open", "options": [{"id": "allow"}, {"id": "deny"}],
                              "irreversible_class": "access", "tokens": toks})
            return {"ok": True}
        if "hub_action" in text:
            m = re.search(r"sha=([0-9a-f]+)", text)
            self.logs.append(f"rehearsal-deploy-dry-run {m.group(1) if m else ''}")
        if "sleep" in text and mode == "send":
            self.sessions[nid]["status"] = "working"
        self._entry(nid, "assistant", " ".join(toks) or "ok")
        return {"ok": True}

    def answer(self, aid, option):
        a = next(a for a in self.asks if a["id"] == aid)
        a["status"] = "answered"
        if self._broken():
            return {"ok": True}
        if aid == "a_start" and option == "start":
            self.sessions["s_w"] = {"id": "s_w", "name": a["spawn"]["name"], "role": "worker", "status": "idle", "parent": "s_mgr"}
            self.model["s_w"] = "claude/claude-opus-4-5"
            self._entry("s_w", "assistant", " ".join(a["spawn"]["tokens"]))
        if aid == "a_acc":
            self._entry(a["node"], "assistant", " ".join(a["tokens"]))
        return {"ok": True}

    def set_model(self, nid, model):
        if not self._broken():
            self.model[nid] = model
        return {"ok": True}

    def to_elixir(self):
        if not self._broken():
            self.runtime, self.root_pid = "elixir", None
        return {"ok": True}

    def to_ts(self):
        if not self._broken():
            self.runtime, self.root_pid = "ts", 4343
        return {"ok": True}

    def files_containing(self, needle, since=0.0):
        return ["actions/act_dry.log"] if any(needle in l for l in self.logs) else []

    def lili(self, request, interactive):
        print("\n=== LILI ACTION NEEDED (dry run: simulated) ===\n" + request + "\n", flush=True)
        if not self._broken():
            for s in self.sessions.values():
                if s["status"] == "working":
                    s["status"] = "idle"
                    self._entry(s["id"], "assistant", "RH-RESTART-DONE-" + STAMP_HOLDER[0])


STAMP_HOLDER = ["dry"]

# --------------------------------------------------------------------------- helpers


def text_of(entry):
    b = entry.get("body")
    return b if isinstance(b, str) else json.dumps(b)


def said(st, nid, token, role="assistant"):
    for e in st["transcripts"].get(nid, []):
        if (role is None or e.get("role") == role or e.get("kind") == role) and token in text_of(e):
            return e
    return None


def by_name(st, name):
    return next((s for s in st["sessions"] if s.get("name") == name), None)


def wait(hub, pred, timeout_s, what, poll_s=2.0, clock=time.monotonic, nap=time.sleep):
    """Poll state until pred(state) is truthy; returns (state, value). Raises Fail with the last state summary."""
    end = clock() + timeout_s
    while True:
        st = hub.state()
        v = pred(st)
        if v:
            return st, v
        if clock() >= end:
            raise Fail(f"timed out after {timeout_s}s waiting for {what}")
        nap(poll_s)


def alt_model(cur):
    if not cur:
        return None
    return cur.replace("opus", "sonnet") if "opus" in cur else cur.replace("sonnet", "opus")


# --------------------------------------------------------------------------- scenario


class Run:
    def __init__(self, hub, stamp, args, out=print):
        self.hub, self.s, self.a, self.out = hub, stamp, args, out
        self.results, self.ctx = [], {}
        self.t = args.turn_timeout
        # per-run suffix: the copy topic keeps every earlier run's replies, so a stamp-only token
        # could match an old answer
        self.run_id = f"{self.s}-{time.strftime('%H%M%S')}"

    def tok(self, name):
        return f"RH-{name}-{self.run_id}"

    def check(self, cid, title, fn):
        if hasattr(self.hub, "check"):
            self.hub.check = cid
        t0 = time.monotonic()
        try:
            ev = fn() or ""
            ok = True
        except Fail as e:
            ok, ev = False, str(e)
        except Exception as e:  # a harness bug is a FAIL with evidence, not a crash
            ok, ev = False, f"{type(e).__name__}: {e}"
        row = {"id": cid, "check": title, "pass": ok, "evidence": ev, "secs": round(time.monotonic() - t0, 1)}
        self.results.append(row)
        self.out(f"{'PASS' if ok else 'FAIL'}  {cid:<18} {title}  -- {ev}")
        return ok

    # each step returns its evidence string or raises Fail

    def setup(self):
        st = self.hub.state()
        if st.get("error"):
            raise Fail(st["error"])
        if not st.get("root_pid"):
            raise Fail("no live TS root (root.lock pid)")
        if st["runtime"] != "ts":
            raise Fail(f"runtime {st['runtime']}, expected ts")
        self.ctx.update(mgr=st["manager"], jsid=st["root_jsid"], root_pid=st["root_pid"], topic=st["topic"])
        if self.a.model:
            self.hub.set_model(st["manager"], self.a.model)
            wait(self.hub, lambda s: self._model(s, st["manager"]) == self.a.model, 60, f"manager model {self.a.model}")
        seq = st.get("info", {}).get("seq") or 0
        if seq < self.a.min_seq:
            raise Fail(f"topic seq {seq} < {self.a.min_seq}: history not seeded")
        return f"topic {st['topic']} root pid {st['root_pid']} jsid {st['root_jsid']} seq {seq}"

    def _model(self, st, nid):
        s = next((x for x in st["sessions"] if x["id"] == nid), {})
        return s.get("model")

    def turn(self, nid, token, text=None, mode="send"):
        self.hub.send(nid, text or f"Rehearsal check: reply with exactly {token} and nothing else.", mode)
        _, e = wait(self.hub, lambda s: said(s, nid, token), self.t, f"{token} from {nid}")
        return f"{nid} said {token} (ord {e.get('ord')})"

    def manager_ts(self):
        return self.turn(self.ctx["mgr"], self.tok("TS1"))

    def _idle(self, nid, why):
        # a switch refuses a busy manager (busy_after_stop): let the last turn settle first
        wait(self.hub, lambda s: (next((x for x in s["sessions"] if x["id"] == nid), {}).get("status")
                                  not in ("working", "running", "waiting")) or None, self.t, f"{nid} idle before {why}")

    def to_elixir(self):
        self._idle(self.ctx["mgr"], "the switch")
        t0 = time.monotonic()
        self.hub.to_elixir()
        st, _ = wait(self.hub, lambda s: s["runtime"] == "elixir", 60, "runtime elixir")
        if st["root_jsid"] != self.ctx["jsid"]:
            raise Fail(f"manager jsid changed {self.ctx['jsid']} -> {st['root_jsid']}")
        return f"runtime elixir in {time.monotonic() - t0:.1f}s, jsid {st['root_jsid']} kept"

    def manager_elixir(self):
        ev = self.turn(self.ctx["mgr"], self.tok("EX1"))
        st = self.hub.state()
        if not said(st, self.ctx["mgr"], self.tok("TS1")):
            raise Fail("earlier TS turn not in the transcript after the switch")
        return ev + "; TS turn still visible"

    def spawn(self):
        w = self.tok("W1")
        wn = "rh-worker-" + w.split("-")[-1][-4:] + str(int(time.time()) % 1000)
        self.ctx["wname"] = wn
        # a routine spawn starts without a card (TS startsWithoutCard); network is already in the research
        # template, so ask for commits, which research doesn't include: that needs Lili's Start card
        self.hub.send(self.ctx["mgr"], f"Rehearsal check: use hub_spawn to start a worker named {wn} in mode research with access "
                      f'{{"commit": true}} and the task '
                      f"'Reply with exactly {w} and then wait for instructions.' Do nothing else.")
        def card(s):
            if by_name(s, wn):
                raise Fail(f"{wn} started without a start card")
            return next((a for a in s["asks"] if a.get("status") == "open" and
                         any(o.get("id") == "start" for o in a.get("options") or [])), None)
        st, ask = wait(self.hub, card, self.t, "a start card")
        self.hub.answer(ask["id"], "start")
        st, wk = wait(self.hub, lambda s: (lambda x: x if x and said(s, x["id"], w) else None)(by_name(s, wn)),
                      self.t, f"worker {wn} saying {w}")
        self.ctx["w"] = wk["id"]
        return f"start card {ask['id']} answered start; worker {wk['id']} said {w}"

    def access(self):
        w, tok = self.ctx.get("w") or _need("worker"), self.tok("ACC")
        self.hub.send(w, f"Rehearsal check: request access to write dev/reports/rehearsal-{self.s}/ (request access the normal "
                      f"way, an access card for Lili). Once granted, write note.txt there containing {tok} and reply with exactly {tok}.")
        st, ask = wait(self.hub, lambda s: next((a for a in s["asks"] if a.get("status") == "open" and
                                                 any(o.get("id") == "allow" for o in a.get("options") or [])), None),
                       self.t, "an access card")
        self.hub.answer(ask["id"], "allow")
        wait(self.hub, lambda s: said(s, w, tok), self.t, f"{tok} after the grant")
        return f"access card {ask['id']} allowed; worker said {tok}"

    def send_steer_queue(self):
        w = self.ctx.get("w") or _need("worker")
        a, b, c = self.tok("SEND"), self.tok("STEER"), self.tok("QUEUE")
        self.hub.send(w, f"Rehearsal check: run `sleep 20` in bash, then reply with {a}.", "send")
        wait(self.hub, lambda s: (by_name(s, self.ctx["wname"]) or {}).get("status") == "working", 60, "worker working")
        self.hub.send(w, f"Also put {b} in your reply.", "steer")
        self.hub.send(w, f"After that, reply with exactly {c}.", "follow_up")
        wait(self.hub, lambda s: all(said(s, w, x) for x in (a, b, c)), self.t * 2, f"{a}, {b} and {c}")
        return f"send/steer/queue all answered ({a} {b} {c})"

    def model_switch(self):
        w = self.ctx.get("w") or _need("worker")
        cur = self._model(self.hub.state(), w) or self.a.model
        new = self.a.alt_model or alt_model(cur)
        if not new or new == cur:
            raise Fail(f"no alternative to model {cur!r}; pass --alt-model")
        self.hub.set_model(w, new)
        wait(self.hub, lambda s: self._model(s, w) == new, 60, f"model {new}")
        ev = self.turn(w, self.tok("MODEL"))
        return f"{cur} -> {new}; {ev}"

    def restart(self):
        w = self.ctx.get("w") or _need("worker")
        tok = self.tok("RESTART-DONE")
        STAMP_HOLDER[0] = self.run_id
        secs = self.a.restart_sleep
        self.ctx["restart_sleep"] = secs
        self.hub.send(w, f"Rehearsal check: run `sleep {secs}` in a shell (ipython or bash, in the foreground), "
                      f"then reply with exactly {tok}.", "send")
        wait(self.hub, lambda s: (by_name(s, self.ctx["wname"]) or {}).get("status") == "working", 60, "worker working")
        self.hub.lili(f"Restart the Elixir node NOW, while worker {w} is mid-turn (sleep {secs}):\n"
                      f"    systemctl --user restart polianka-elixir\n"
                      f"then press Enter here once the hub page loads again.", not self.a.non_interactive)
        return f"restart requested mid-turn of {w}"

    def recovery(self):
        w = self.ctx.get("w") or _need("worker")
        tok, again = self.tok("RESTART-DONE"), self.tok("RECOVERED")
        try:
            wait(self.hub, lambda s: said(s, w, tok), max(self.t * 2, self.ctx.get("restart_sleep", 0) + 180), tok)
            ev = f"interrupted turn finished ({tok})"
        except Fail:
            ev = f"interrupted turn lost ({tok} never came); "
            ev += self.turn(w, again)
            raise Fail(ev)
        ev += "; " + self.turn(self.ctx["mgr"], self.tok("MGR-AFTER"))
        return ev

    def deploy(self):
        t0 = time.time() - 2
        sha = "0000000"
        self.hub.send(self.ctx["mgr"], f"Rehearsal check: run the deploy action with hub_action deploy sha={sha} "
                      f"(in this copy it only echoes). Then reply with exactly {self.tok('DEPLOY')}.")
        needle = f"rehearsal-deploy-dry-run {sha}"
        _, files = wait(self.hub, lambda s: self.hub.files_containing(needle, t0), self.t, f"a new action log with '{needle}'")
        return f"action ran: {files[0]}"

    def back_to_ts(self):
        self._idle(self.ctx["mgr"], "the switch back")
        t0 = time.monotonic()
        self.hub.to_ts()
        st, _ = wait(self.hub, lambda s: s["runtime"] == "ts" and s.get("root_pid"), 90, "runtime ts with a live root")
        if st["root_jsid"] != self.ctx["jsid"]:
            raise Fail(f"manager jsid changed {self.ctx['jsid']} -> {st['root_jsid']}")
        ev = self.turn(self.ctx["mgr"], self.tok("TS2"))
        return f"TS root pid {st['root_pid']} in {time.monotonic() - t0:.1f}s, jsid kept; {ev}"

    STEPS = [
        ("setup", "TS root live on the seeded copy", "setup"),
        ("manager_ts", "manager turn on TS", "manager_ts"),
        ("to_elixir", "Adopt.to_elixir keeps the session", "to_elixir"),
        ("manager_elixir", "manager turn on Elixir, history kept", "manager_elixir"),
        ("hub_spawn", "hub_spawn with a start card", "spawn"),
        ("access", "access request + answer", "access"),
        ("send_steer_queue", "send, steer and queue", "send_steer_queue"),
        ("model_switch", "model switch", "model_switch"),
        ("host_restart", "host restart mid-turn (Lili)", "restart"),
        ("recovery", "recovery after the restart", "recovery"),
        ("deploy_dry_run", "deploy action dry run (echo)", "deploy"),
        ("back_to_ts", "switch back to TS", "back_to_ts"),
    ]
    # later steps that cannot run without an earlier one
    NEEDS = {"manager_elixir": "to_elixir", "access": "hub_spawn", "send_steer_queue": "hub_spawn",
             "model_switch": "hub_spawn", "host_restart": "hub_spawn", "recovery": "host_restart"}

    def all(self, only=None):
        passed = set()
        for cid, title, meth in self.STEPS:
            if only and cid not in only:
                continue
            need = self.NEEDS.get(cid)
            if cid != "setup" and "setup" not in passed and not only:
                self.results.append({"id": cid, "check": title, "pass": False, "evidence": "skipped: setup failed"})
                self.out(f"FAIL  {cid:<18} {title}  -- skipped: setup failed")
                continue
            if need and need not in passed and not only:
                self.results.append({"id": cid, "check": title, "pass": False, "evidence": f"skipped: {need} failed"})
                self.out(f"FAIL  {cid:<18} {title}  -- skipped: {need} failed")
                continue
            if self.check(cid, title, getattr(self, meth)):
                passed.add(cid)
        return self.results


def _need(what):
    raise Fail(f"no {what} from an earlier check")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    m = ap.add_mutually_exclusive_group(required=True)
    m.add_argument("--dry-run", action="store_true")
    m.add_argument("--live", action="store_true")
    ap.add_argument("--dir", help="the rehearsal dir from jcode_copy.sh (has env.sh, proj/)")
    ap.add_argument("--slug")
    ap.add_argument("--model", help="set the manager's model first (provider/id), e.g. the Claude model to rehearse")
    ap.add_argument("--alt-model", help="model to switch the worker to (default: opus<->sonnet of its current one)")
    ap.add_argument("--turn-timeout", type=float, default=240)
    ap.add_argument("--min-seq", type=int, default=100, help="seeded history: the topic needs at least this many events")
    ap.add_argument("--only", action="append", help="run only these check ids (repeatable)")
    ap.add_argument("--fault", help="dry run: break this check's effect (it must FAIL)")
    ap.add_argument("--restart-sleep", type=int, default=60, help="worker sleep during the restart check (s); longer when Lili approves the restart by card")
    ap.add_argument("--non-interactive", action="store_true", help="do not wait for Lili (the restart check FAILs)")
    a = ap.parse_args(argv)

    d = Path(a.dir) if a.dir else None
    env = {}
    if d and (d / "env.sh").exists():
        for k, v in re.findall(r"(RH_[A-Z]+)=(\S+)", (d / "env.sh").read_text()):
            env[k] = v
    stamp = env.get("RH_STAMP") or time.strftime("%m%d%H%M%S", time.gmtime())
    if a.dry_run:
        hub = Dry(a.fault)
        a.turn_timeout = min(a.turn_timeout, 1)
        a.non_interactive = True
        global wait
        _w = wait
        wait = lambda h, p, t, w, **k: _w(h, p, min(t, 1), w, poll_s=0, **k)  # noqa: E731  state is synchronous
    else:
        if not d:
            ap.error("--live needs --dir")
        hub = Live(d / "proj", a.slug or env.get("RH_SLUG"))
    run = Run(hub, stamp, a)
    res = run.all(a.only)
    n = sum(r["pass"] for r in res)
    print(f"\n{n}/{len(res)} checks pass ({'dry run' if a.dry_run else 'live'})")
    if d and d.exists():
        (d / ("result.dry.json" if a.dry_run else "result.json")).write_text(json.dumps(
            {"stamp": stamp, "mode": "dry" if a.dry_run else "live", "results": res}, indent=1))
    return 0 if n == len(res) else 1


if __name__ == "__main__":
    sys.exit(main())
