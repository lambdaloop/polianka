"""Headless check that a streaming assistant reply is shown once on a session page (/n/<nid>), during the
stream and after it. Samples the DOM every 100 ms and counts the visible copies of the reply: the live
partial (#live-<nid>) plus transcript entries that hold the reply's opening words.

usage: python scripts/dup_stream_check.py URL NID [--cookie NAME=VALUE] [--send TEXT] [--marker TEXT]
         [--mode plain|reconnect|reload] [--secs N] [--out samples.jsonl]
  --send     type TEXT into the composer (e.g. "text 300 60" for the fake LLM), else just watch
  --marker   text that identifies one reply message (repeatable; default "w0 w1 w2", the first words of a
             fake-LLM `text N` reply; "s0w0 s0w1" ... for `steps K N`). Entries already shown at load are ignored
  --mode     reconnect: liveSocket.disconnect()/connect() mid-stream; reload: page.reload() mid-stream;
             idle-reconnect: --pre-send a first message, let it finish, reconnect while idle, then --send
exit 1 when any sample shows more than one visible copy of a message."""
import argparse, json, os, sys, time

sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from shots import chromium_path  # noqa: E402
from playwright.sync_api import sync_playwright  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("url"); ap.add_argument("nid")
ap.add_argument("--cookie", default=os.environ.get("PE_COOKIE"))
ap.add_argument("--send"); ap.add_argument("--marker", action="append")
ap.add_argument("--mode", default="plain", choices=["plain", "reconnect", "reload", "idle-reconnect"])
ap.add_argument("--pre-send", help="idle-reconnect: send this first, wait --pre-secs, reconnect the LiveView while idle, then --send")
ap.add_argument("--pre-secs", type=float, default=8)
ap.add_argument("--secs", type=float, default=30); ap.add_argument("--out")
a = ap.parse_args()
markers = a.marker or ["w0 w1 w2"]
url = a.url.rstrip("/")

# every element directly in the transcript or the live box whose text holds the marker
JS = r"""([nid, markers, base]) => {
  const vis = el => !!(el.offsetParent || el.getClientRects().length) && !el.closest('[hidden]');
  const out = [];
  for (const marker of markers) {
  const tx = document.getElementById('transcript-' + nid);
  for (const el of (tx ? tx.children : [])) if (el.textContent.includes(marker) && !base.includes(el.id))
    out.push({m: marker, where: 'entry', id: el.id, cls: el.className, kind: el.dataset.kind || null, vis: vis(el), len: el.textContent.trim().length});
  const lv = document.getElementById('live-' + nid);
  if (lv && lv.textContent.includes(marker))
    out.push({m: marker, where: 'live', id: lv.id, live: lv.dataset.live || null, vis: vis(lv), len: lv.textContent.trim().length});
  for (const el of document.querySelectorAll('#pending-' + nid + ' > *')) if (el.textContent.includes(marker))
    out.push({m: marker, where: 'pending', id: el.id, vis: vis(el), len: el.textContent.trim().length});
  }
  const conn = !!document.querySelector('[data-phx-main].phx-connected');
  return {conn, hits: out};
}"""

bad, n, last = 0, 0, None
out = open(a.out, "w") if a.out else None
with sync_playwright() as p:
    b = p.chromium.launch(executable_path=chromium_path())
    ctx = b.new_context(viewport={"width": 1280, "height": 900})
    if a.cookie:
        k, v = a.cookie.split("=", 1)
        ctx.add_cookies([{"name": k, "value": v, "url": url}])
    page = ctx.new_page()
    page.goto(f"{url}/n/{a.nid}")
    page.wait_for_selector("[data-phx-main].phx-connected", timeout=20000)
    base = page.evaluate("nid => [...(document.getElementById('transcript-' + nid) || {children: []}).children].map(e => e.id)", a.nid)
    if a.mode == "idle-reconnect" and a.pre_send:
        page.fill(f"#msg-{a.nid}", a.pre_send)
        page.press(f"#msg-{a.nid}", "Enter")
        page.wait_for_timeout(int(a.pre_secs * 1000))
        print("-- idle reconnect")
        page.evaluate("() => { liveSocket.disconnect(); setTimeout(() => liveSocket.connect(), 500) }")
        page.wait_for_timeout(1500)
        page.wait_for_selector("[data-phx-main].phx-connected", timeout=20000)
    if a.send:
        page.fill(f"#msg-{a.nid}", a.send)
        page.press(f"#msg-{a.nid}", "Enter")
    t0, acted, seen = time.time(), False, False
    while time.time() - t0 < a.secs:
        try:
            s = page.evaluate(JS, [a.nid, markers, base])
        except Exception as e:  # navigation in progress
            s = {"conn": False, "hits": [], "err": str(e)[:80]}
        s["t"] = round(time.time() - t0, 2)
        visible = [h for h in s["hits"] if h["vis"]]
        s["copies"] = max([sum(1 for h in visible if h["m"] == m) for m in markers])
        seen = seen or bool(visible)
        if out:
            out.write(json.dumps(s) + "\n")
        key = json.dumps([(h["m"], h["where"], h["id"], h.get("live")) for h in visible])
        if s["copies"] > 1:
            bad += 1
        if key != last:
            print(f"t={s['t']:6.2f} conn={s['conn']} copies={s['copies']} " + " | ".join(
                f"{h['m'][:4]}@{h['where']}#{h['id'][-12:]}{'[' + str(h.get('live')) + ']' if h['where'] == 'live' else ''} len={h['len']}" for h in visible))
            last = key
        n += 1
        if seen and not acted and s["t"] > 4 and a.mode in ("reconnect", "reload"):
            acted = True
            print(f"t={s['t']:6.2f} -- {a.mode}")
            if a.mode == "reconnect":
                page.evaluate("() => { liveSocket.disconnect(); setTimeout(() => liveSocket.connect(), 800) }")
            else:
                page.reload()
                page.wait_for_selector("[data-phx-main].phx-connected", timeout=20000)
        page.wait_for_timeout(100)
    b.close()
print(f"{'FAIL' if bad else 'PASS'} {a.mode}: {n} samples, {bad} with more than one visible copy of a message" + ("" if seen else " (reply never seen)"))
sys.exit(1 if bad or not seen else 0)
