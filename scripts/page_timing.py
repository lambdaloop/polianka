"""Page load timing for the session page against a running autologin hub.

usage: scripts/page_timing.sh URL [--runs N] [--json OUT] PATH [PATH ...]
  e.g. scripts/page_timing.sh http://127.0.0.1:8457 /t/t_01M7XDFDD2KVA2AVE6Y65G7JGF /n/s_01M7ZQZAGA3C64HFN295PNE9GT

Per path, N cold runs (fresh browser context: no cache, no cookies beyond autologin) and N warm runs
(same context, page reloaded). Reports medians of:
  ttfb       responseStart of the final document (after the /t -> /n redirect)
  fcp        first-contentful-paint
  tx         first moment a transcript entry is in the DOM *and* the scroller is at the bottom
             (MutationObserver installed before any page script runs)
  live       LiveView socket connected ([data-phx-main].phx-connected)
  jump       max distance from bottom seen after the first entry painted (0 = no visible jump)
"""
import sys, os, json, statistics, argparse
sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from shots import chromium_path
from playwright.sync_api import sync_playwright

PROBE = r"""
(() => {
  const t0 = performance.timeOrigin; window.__pt = {tx: null, jumps: [], atBottomFirst: null};
  const sc = () => document.querySelector('[id^="transcript-"]');
  const scroller = (el) => { while (el && el !== document.body) { const s = getComputedStyle(el);
      if (/(auto|scroll)/.test(s.overflowY) && el.scrollHeight > el.clientHeight) return el; el = el.parentElement; }
    return document.scrollingElement; };
  let last = null;
  const frame = () => {
    const tx = sc();
    if (tx && tx.querySelector('.entry')) {
      const s = scroller(tx);
      const gap = s.scrollHeight - s.clientHeight - s.scrollTop;
      const dist = Math.abs(gap);
      if (window.__pt.tx === null) { window.__pt.tx = performance.now(); window.__pt.atBottomFirst = dist < 4;
        window.__pt.firstGap = gap; }
      // visible jump = the view leaves the bottom (gap grows); prepends/pinned appends keep gap 0
      if (dist > 4) window.__pt.jumps.push(dist);
      last = s.scrollTop;
    }
    if (performance.now() < 15000) requestAnimationFrame(frame);
  };
  requestAnimationFrame(frame);
})();
"""


def measure(page, url):
    page.goto(url, wait_until="commit")
    page.wait_for_selector("[data-phx-main].phx-connected", timeout=20000)
    page.wait_for_function("window.__pt && window.__pt.tx !== null", timeout=20000)
    page.wait_for_timeout(600)  # watch for late jumps
    r = page.evaluate("""() => { const n = performance.getEntriesByType('navigation')[0];
      const p = performance.getEntriesByName('first-contentful-paint')[0];
      return {ttfb: n.responseStart, fcp: p ? p.startTime : null, tx: window.__pt.tx,
              jump: Math.max(0, ...window.__pt.jumps), at_bottom_first: window.__pt.atBottomFirst,
              gap: window.__pt.firstGap, live: window.__live || null}; }""")
    return r


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("url"); ap.add_argument("paths", nargs="+")
    ap.add_argument("--runs", type=int, default=5); ap.add_argument("--json")
    a = ap.parse_args()
    out = {}
    with sync_playwright() as p:
        b = p.chromium.launch(executable_path=chromium_path())
        for path in a.paths:
            url = a.url.rstrip("/") + path
            res = {"cold": [], "warm": []}
            for _ in range(a.runs):
                ctx = b.new_context(viewport={"width": 1400, "height": 900})
                ctx.add_init_script(PROBE)
                pg = ctx.new_page()
                res["cold"].append(measure(pg, url))
                ctx.close()
            ctx = b.new_context(viewport={"width": 1400, "height": 900}); ctx.add_init_script(PROBE)
            pg = ctx.new_page(); measure(pg, url)
            for _ in range(a.runs):
                res["warm"].append(measure(pg, url))
            ctx.close()
            out[path] = res
            for mode, rs in res.items():
                med = lambda k: statistics.median([r[k] for r in rs if r[k] is not None] or [float("nan")])
                print(f"{path:45s} {mode:4s} ttfb={med('ttfb'):7.0f} fcp={med('fcp'):7.0f} tx={med('tx'):7.0f} "
                      f"maxjump={max(r['jump'] for r in rs):6.0f} bottom_first={all(r['at_bottom_first'] for r in rs)}")
        b.close()
    if a.json:
        json.dump(out, open(a.json, "w"), indent=1)


main()
