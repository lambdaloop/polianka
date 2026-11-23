"""Browser -> session send latency with the optimistic composer echo (session page, real LiveView).

Per send: click Send (t0 = the click's event.timeStamp, same clock as performance.now()),
  echo = the optimistic ghost bubble #pend-<idem> is in the DOM (MutationObserver),
  sent = the server's "sent" push for that idem arrives on the LiveView socket. The server pushes it
         only after PoliankaWeb.Actions.send recorded the hub command (the "rpc" prompt the session's
         harness picks up), so click -> sent is an upper bound on click -> command recorded.
Reports n, p50, p95, max for both against the 100 ms target.

usage: scripts/latency_check.sh BASE_URL NID [-n 30] [--width 1280] [--json out.json]
(exit 1 if a send was not echoed/confirmed or the echo p95 misses the target)"""
import json
import os
import sys
import time

sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from playwright.sync_api import sync_playwright  # noqa: E402

try:
    from shots import chromium_path  # type: ignore
except Exception:  # pragma: no cover
    chromium_path = None

args = sys.argv[1:]


def opt(k, d):
    if k in args:
        i = args.index(k); v = args[i + 1]; del args[i:i + 2]; return v
    return d


n = int(opt("-n", "30")); width = int(opt("--width", "1280")); out = opt("--json", None)
TARGET = float(os.environ.get("LATENCY_TARGET_MS", "100"))
base, nid = args[0].rstrip("/"), args[1]

# installed before the page's scripts: tap the LiveView socket's inbound frames for "sent" pushes
INIT = r"""
(() => {
  window.__lat = {sent: {}, failed: {}};
  const WS = window.WebSocket;
  window.WebSocket = function (...a) {
    const ws = new WS(...a);
    ws.addEventListener("message", (ev) => {
      const t = performance.now();
      if (typeof ev.data !== "string" || ev.data.indexOf('"idem"') < 0) return;
      for (const m of ev.data.matchAll(/"(sent|send_failed)",\{[^}]*"idem":"([^"]+)"/g))
        (m[1] === "sent" ? window.__lat.sent : window.__lat.failed)[m[2]] ??= t;
    });
    return ws;
  };
  window.WebSocket.prototype = WS.prototype;
  Object.assign(window.WebSocket, {CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3});
})();
"""

ARM = r"""(nid) => new Promise((resolve) => {
  const form = document.getElementById("composer-" + nid), idem = form.querySelector("[data-idem]").value;
  const r = {idem};
  const box = document.getElementById("pending-" + nid);
  const mo = new MutationObserver(() => {
    if (r.echo == null && document.getElementById("pend-" + idem)) { r.echo = performance.now(); mo.disconnect(); }
  });
  mo.observe(box || document.body, {childList: true, subtree: true});
  form.addEventListener("click", (e) => { if (r.t0 == null && e.target.closest("button")) r.t0 = e.timeStamp; }, {capture: true, once: true});
  window.__cur = r;
  resolve(idem);
})"""


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, max(0, int(round(q / 100 * len(xs) + 0.5)) - 1))]


with sync_playwright() as p:
    kw = {"executable_path": chromium_path()} if chromium_path else {}
    br = p.chromium.launch(**kw)
    pg = br.new_context(viewport={"width": width, "height": 900}).new_page()
    pg.add_init_script(INIT)
    pg.goto(f"{base}/n/{nid}", wait_until="networkidle")
    pg.wait_for_selector(".phx-connected", timeout=15000)
    ta = pg.locator(f"#msg-{nid}")
    btn = pg.locator(f"#composer-{nid} button[data-send]").last
    rows, bad = [], 0
    for i in range(n):
        ta.fill(f"latency probe {i} {time.time():.3f}")
        idem = pg.evaluate(ARM, nid)
        btn.click()
        try:
            pg.wait_for_function("(i) => window.__cur.echo != null && (window.__lat.sent[i] != null || window.__lat.failed[i] != null)", arg=idem, timeout=5000)
        except Exception:  # noqa: BLE001
            pass
        r = pg.evaluate("(i) => Object.assign({}, window.__cur, {sent: window.__lat.sent[i], failed: window.__lat.failed[i]})", idem)
        echo = r["echo"] - r["t0"] if r.get("echo") is not None and r.get("t0") is not None else None
        sent = r["sent"] - r["t0"] if r.get("sent") is not None and r.get("t0") is not None else None
        if echo is None or sent is None:
            bad += 1
        rows.append({"i": i, "idem": idem, "echo_ms": echo, "sent_ms": sent, "failed": r.get("failed") is not None})
        print(f"{i:3d} echo {echo if echo is None else round(echo, 1)} ms  sent {sent if sent is None else round(sent, 1)} ms{'  SEND_FAILED' if r.get('failed') else ''}", flush=True)
        pg.wait_for_timeout(150)
    br.close()

res = {"n": n, "target_ms": TARGET, "width": width}
for k in ("echo_ms", "sent_ms"):
    xs = [r[k] for r in rows if r[k] is not None]
    if xs:
        res[k] = {"n": len(xs), "p50": round(pct(xs, 50), 1), "p95": round(pct(xs, 95), 1), "max": round(max(xs), 1)}
        print(f"{k[:-3]:5s} n={len(xs)} p50={res[k]['p50']} ms p95={res[k]['p95']} ms max={res[k]['max']} ms "
              f"({'within' if res[k]['p95'] <= TARGET else 'OVER'} the {TARGET:.0f} ms target)")
res["missing"] = bad
if out:
    with open(out, "w") as f:
        json.dump({"summary": res, "rows": rows}, f, indent=1)
sys.exit(1 if bad or res.get("echo_ms", {}).get("p95", 1e9) > TARGET else 0)
