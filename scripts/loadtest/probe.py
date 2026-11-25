#!/usr/bin/env python3
"""Load-test probe against a TEST instance (never the live hub).

Measures, from a real browser (playwright, the Lili path) and plain HTTP:
  send_click_to_sent   click on Send -> the server's "sent" push on the LiveView socket
  send_click_to_injected  click -> fake LLM request whose last user message carries the token
                       (the request is how jcode injects a message into a turn)
  page_load_connected  goto -> .phx-connected (LiveView mounted), for manager, overview, session pages
  http_<page>          server response time of the same pages (no browser)

usage: probe.py RUN_DIR LABEL [--sends N] [--loads N] [--json OUT]
Reads RUN_DIR/setup.json (topic, manager, port), RUN_DIR/cookie.txt, RUN_DIR/llm.log.
Output: a p50/p95/max table on stdout, and JSON to OUT (default RUN_DIR/results/LABEL.json).
"""
import json, os, statistics, sys, time, urllib.request

from playwright.sync_api import sync_playwright  # noqa: E402

args = sys.argv[1:]


def opt(k, d):
    if k in args:
        i = args.index(k)
        v = args[i + 1]
        del args[i:i + 2]
        return v
    return d


sends = int(opt("--sends", "20"))
loads = int(opt("--loads", "20"))
out_json = opt("--json", None)
run, label = args[0].rstrip("/"), args[1]
setup = json.load(open(f"{run}/setup.json"))
base = f"http://127.0.0.1:{setup['port']}"
cookie = open(f"{run}/cookie.txt").read().strip()
tid, nid = setup["topic"], setup["manager"]
LLM_LOG = f"{run}/llm.log"
SLOW_LOG = f"{run}/data/slow.log"

INIT = r"""
(() => {
  window.__lat = {sent: {}};
  const WS = window.WebSocket;
  window.WebSocket = function (...a) {
    const ws = new WS(...a);
    ws.addEventListener("message", (ev) => {
      const t = performance.now();
      if (typeof ev.data !== "string" || ev.data.indexOf('"idem"') < 0) return;
      for (const m of ev.data.matchAll(/"sent",\{[^}]*"idem":"([^"]+)"/g)) window.__lat.sent[m[1]] ??= t;
    });
    return ws;
  };
  window.WebSocket.prototype = WS.prototype;
  Object.assign(window.WebSocket, {CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3});
})();
"""

ARM = r"""(nid) => {
  const form = document.getElementById("composer-" + nid);
  const idem = form.querySelector("[data-idem]").value;
  const r = {idem, t0: null};
  form.addEventListener("click", (e) => { if (r.t0 == null && e.target.closest("button")) r.t0 = e.timeStamp; }, {capture: true, once: true});
  window.__cur = r;
  return idem;
}"""


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    return xs[min(len(xs) - 1, max(0, int(round(q / 100 * len(xs) + 0.5)) - 1))]


class LlmTail:
    """Reads new fake-LLM request lines since the last call (offset tracked, no rescans)."""

    def __init__(self):
        self.off = os.path.getsize(LLM_LOG) if os.path.exists(LLM_LOG) else 0

    def new(self):
        if not os.path.exists(LLM_LOG):
            return []
        with open(LLM_LOG) as f:
            f.seek(self.off)
            data = f.read()
            self.off = f.tell()
        return [json.loads(l) for l in data.splitlines() if l.strip()]


def http_time(path):
    req = urllib.request.Request(base + path, headers={"Cookie": f"_polianka_elixir={cookie}"})
    t = time.perf_counter()
    with urllib.request.urlopen(req, timeout=60) as r:
        r.read()
        code = r.status
    return (time.perf_counter() - t) * 1000, code


def slow_count():
    if not os.path.exists(SLOW_LOG):
        return 0
    with open(SLOW_LOG) as f:
        return sum(1 for _ in f)


pages = {
    "manager": f"/t/{tid}",
    "overview": f"/t/{tid}/overview",
    "session": f"/n/{nid}",
}
res = {"label": label, "run": run, "sends": sends, "loads": loads, "measures": {}, "errors": []}
slow0 = slow_count()
m = res["measures"]
m.setdefault("send_click_to_sent_ms", [])
m.setdefault("send_click_to_injected_ms", [])
m.setdefault("send_missing", 0)
for k in pages:
    m.setdefault(f"page_load_connected_ms_{k}", [])
    m.setdefault(f"http_{k}_ms", [])

# HTTP server response times (no browser)
for _ in range(loads):
    for k, p in pages.items():
        try:
            ms, code = http_time(p)
            m[f"http_{k}_ms"].append(ms)
        except Exception as e:  # noqa: BLE001
            res["errors"].append(f"http {k}: {e!r}")

with sync_playwright() as p:
    chromium = os.environ.get("PE_CHROMIUM")
    kw = {"executable_path": chromium} if chromium else {}
    br = p.chromium.launch(**kw)
    ctx = br.new_context(viewport={"width": 1280, "height": 900})
    ctx.add_cookies([{"name": "_polianka_elixir", "value": cookie, "url": base}])
    pg = ctx.new_page()
    pg.add_init_script(INIT)

    # page loads: goto -> LiveView mounted (.phx-connected)
    for _ in range(loads):
        for k, path in pages.items():
            try:
                t = time.perf_counter()
                pg.goto(base + path, wait_until="load", timeout=60000)
                pg.wait_for_selector(".phx-connected", timeout=60000)
                m[f"page_load_connected_ms_{k}"].append((time.perf_counter() - t) * 1000)
            except Exception as e:  # noqa: BLE001
                res["errors"].append(f"load {k}: {e!r}")

    # send probe on the manager's session page: click -> sent push -> LLM request with the token
    pg.goto(base + pages["session"], wait_until="load", timeout=60000)
    pg.wait_for_selector(".phx-connected", timeout=60000)
    ta = pg.locator(f"#msg-{nid}")
    btn = pg.locator(f"#composer-{nid} button[data-send]").last
    tail = LlmTail()
    for i in range(sends):
        tok = f"lt{label}{i}x{int(time.time() * 1000)}"
        ta.fill(f"text 3 5 {tok}")
        idem = pg.evaluate(ARM, nid)
        wall0 = time.time()
        btn.click()
        try:
            pg.wait_for_function("(i) => window.__lat.sent[i] !== undefined", arg=idem, timeout=30000)
            t0 = pg.evaluate("() => window.__cur.t0")
            ts = pg.evaluate("(i) => window.__lat.sent[i]", idem)
            m["send_click_to_sent_ms"].append(ts - t0)
        except Exception as e:  # noqa: BLE001
            res["errors"].append(f"send {i} sent: {e!r}")
        # wait up to 30 s for the LLM request that carries this token
        hit = None
        dl = time.time() + 30
        while hit is None and time.time() < dl:
            for rec in tail.new():
                if tok in rec.get("last_user", ""):
                    hit = rec["t"]
                    break
            if hit is None:
                time.sleep(0.02)
        if hit is None:
            m["send_missing"] += 1
        else:
            m["send_click_to_injected_ms"].append((hit - wall0) * 1000)
        time.sleep(1.0)  # let the turn finish before the next send
    br.close()

m["slow_log_lines_added"] = [slow_count() - slow0]

rows = []
for k, v in m.items():
    if isinstance(v, list) and v:
        rows.append((k, len(v), pct(v, 50), pct(v, 95), max(v)))
    elif isinstance(v, list):
        rows.append((k, 0, None, None, None))
print(f"{'measure':34s} {'n':>4s} {'p50':>9s} {'p95':>9s} {'max':>9s}")
for k, n, p50, p95, mx in rows:
    f = lambda x: "-" if x is None else f"{x:9.1f}"
    print(f"{k:34s} {n:4d} {f(p50)} {f(p95)} {f(mx)}")
print("send_missing", m["send_missing"], "slow_log_lines_added", m["slow_log_lines_added"], "errors", len(res["errors"]))
for e in res["errors"][:5]:
    print("  error:", e[:200])

os.makedirs(f"{run}/results", exist_ok=True)
path = out_json or f"{run}/results/{label}.json"
with open(path, "w") as f:
    json.dump(res, f, indent=1)
print("wrote", path)
