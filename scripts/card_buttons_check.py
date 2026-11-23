"""Phone-width check of ask cards (Start, access, action, plain ask) on a session page: every option
button must be visible, inside the viewport, hit-testable (nothing on top) and pass a trial click,
with no horizontal page scroll. Screenshots per width and card.

usage: scripts/card_buttons_check.sh BASE_URL NID OUT_DIR [--widths 390,360] [--cards a_1,a_2]
(exit 1 on any failure)"""
import os
import sys

sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from playwright.sync_api import sync_playwright  # noqa: E402

try:
    from shots import chromium_path  # type: ignore
except Exception:  # pragma: no cover
    chromium_path = None

args = sys.argv[1:]
opt = {}
while "--widths" in args or "--cards" in args:
    for k in ("--widths", "--cards"):
        if k in args:
            i = args.index(k); opt[k] = args[i + 1].split(","); del args[i:i + 2]
base, nid, out = args[0].rstrip("/"), args[1], args[2]
widths = [int(w) for w in opt.get("--widths", ["390", "360"])]
want = opt.get("--cards")
os.makedirs(out, exist_ok=True)

PROBE = r"""(b) => {
  const r = b.getBoundingClientRect(), W = document.documentElement.clientWidth;
  const cx = r.left + r.width / 2, cy = r.top + r.height / 2, hit = document.elementFromPoint(cx, cy);
  return {left: r.left, right: r.right, w: r.width, h: r.height, W,
          hit: !!hit && (hit === b || b.contains(hit)), label: b.textContent.trim()};
}"""

fails = 0


def rec(ok, msg):
    global fails
    fails += 0 if ok else 1
    print(("PASS " if ok else "FAIL ") + msg, flush=True)


with sync_playwright() as p:
    kw = {"executable_path": chromium_path()} if chromium_path else {}
    br = p.chromium.launch(**kw)
    for w in widths:
        ctx = br.new_context(viewport={"width": w, "height": 800}, device_scale_factor=2, is_mobile=True, has_touch=True)
        pg = ctx.new_page()
        pg.goto(f"{base}/n/{nid}", wait_until="networkidle")
        pg.wait_for_selector("[data-phx-main].phx-connected, .phx-connected", timeout=15000)
        iw = pg.evaluate("() => innerWidth")
        rec(iw == w, f"{w}px mobile layout viewport not widened by content: innerWidth {iw}")
        cards = pg.locator(".card.ask")
        ids = [cards.nth(i).get_attribute("id") for i in range(cards.count())]
        ids = [i for i in ids if i and (not want or any(i.endswith(c) for c in want))]
        rec(bool(ids), f"{w}px: {len(ids)} ask cards on /n/{nid}")
        for cid in ids:
            card = pg.locator(f"#{cid}")
            pop = cid.startswith("dask-")   # copy inside the header's decisions popover
            pg.evaluate("(o) => { const d = document.getElementById('decisions'); if (d) d.open = o }", pop)
            card.evaluate("(c) => { for (let d = c.closest('details'); d; d = d.parentElement && d.parentElement.closest('details')) d.open = true }")
            if not card.is_visible():
                rec(False, f"{w}px {cid}: not visible")
                continue
            kind = (card.get_attribute("class") or "").split()
            btns = card.locator(".opts > button, .ask-always button, .ask-free button")
            n = btns.count()
            rec(n > 0, f"{w}px {cid} {[k for k in kind if k.startswith('ask-')]}: {n} buttons")
            if pop:
                pg.screenshot(path=os.path.join(out, f"{w}-{cid}-popover.png"))
            card.evaluate("(c) => c.scrollIntoView({block: 'center'})")
            card.screenshot(path=os.path.join(out, f"{w}-{cid}.png"))
            for i in range(n):
                b = btns.nth(i)
                b.evaluate("(b) => b.scrollIntoView({block: 'center', inline: 'nearest'})")
                pg.wait_for_timeout(50)
                pr = b.evaluate(PROBE)
                inside = pr["left"] >= -0.5 and pr["right"] <= pr["W"] + 0.5 and pr["w"] > 0 and pr["h"] > 0
                trial = None
                for _ in range(3):   # the transcript's stick-to-bottom hook can re-scroll between Playwright's scroll and click
                    try:
                        b.evaluate("(b) => b.scrollIntoView({block: 'center'})")
                        b.click(trial=True, timeout=1500); trial = True; break
                    except Exception as e:  # noqa: BLE001
                        trial = str(e).splitlines()[0] + (" (disabled)" if b.is_disabled() else "")
                rec(b.is_visible() and inside and pr["hit"] and trial is True,
                    f"{w}px {cid} button {pr['label']!r}: x {pr['left']:.0f}..{pr['right']:.0f} of {pr['W']}, hit={pr['hit']}, trial={trial}")
        for opened in (False, True):
            pg.evaluate("(o) => { const d = document.getElementById('decisions'); if (d) d.open = o }", opened)
            pg.mouse.move(w / 2, 400); pg.mouse.wheel(400, 0); pg.wait_for_timeout(100)
            sx = pg.evaluate("() => { window.scrollTo(1000, window.scrollY); return [window.scrollX, document.scrollingElement.scrollWidth] }")
            rec(sx[0] == 0, f"{w}px decisions {'open' if opened else 'closed'}: no horizontal page scroll (scrollX after scroll attempts {sx[0]}, scrollWidth {sx[1]})")
            pg.evaluate("() => window.scrollTo(0, window.scrollY)")
        pg.screenshot(path=os.path.join(out, f"{w}-page.png"), full_page=False)
        ctx.close()
    br.close()
print(f"{fails} failures")
sys.exit(1 if fails else 0)
