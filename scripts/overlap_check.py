"""Headless check that no visible text overlaps other text on hub pages, and that no raw
Elixir term (%{...}) is shown. Saves a screenshot per page.
usage: [PE_COOKIE=NAME=VALUE] scripts/overlap_check.sh URL OUT_DIR PATH [PATH ...]   (exit 1 on any failure)"""
import sys, os
sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from shots import chromium_path
from playwright.sync_api import sync_playwright

url, out, paths = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3:]
os.makedirs(out, exist_ok=True)

# text-bearing leaf boxes (elements with their own non-blank text), visible and on screen;
# report pairs whose boxes intersect by more than 3 px each way and are not ancestor/descendant
JS = r"""() => {
  // text rects are unclipped: cut them to every overflow-clipping ancestor (ellipsis, scrollers)
  const clip = (el, r) => {
    let l = r.left, t = r.top, rt = r.right, b = r.bottom;
    for (let a = el; a && a !== document.body; a = a.parentElement) {
      const cs = getComputedStyle(a);
      if (cs.overflowX !== 'visible' || cs.overflowY !== 'visible') {
        const c = a.getBoundingClientRect();
        l = Math.max(l, c.left); t = Math.max(t, c.top); rt = Math.min(rt, c.right); b = Math.min(b, c.bottom);
      }
    }
    return (rt - l > 0 && b - t > 0) ? {left: l, top: t, right: rt, bottom: b, width: rt - l, height: b - t} : null;
  };
  // both texts visible at the shared point: nothing opaque between the upper text and the lower one
  const bothVisible = (a, b, x, y) => {
    const st = document.elementsFromPoint(x, y);
    const ia = st.findIndex(e => a.contains(e) || e === a), ib = st.findIndex(e => b.contains(e) || e === b);
    if (ia < 0 && ib < 0) return false;
    if (ia < 0 || ib < 0) return false;
    const [hi, lo] = ia < ib ? [ia, ib] : [ib, ia], low = st[lo];
    for (let k = hi + 1; k < lo; k++) {
      const e = st[k]; if (e.contains(low)) continue;
      const bg = getComputedStyle(e).backgroundColor;
      if (bg && bg !== 'transparent' && !/rgba\(.*,\s*0\)$/.test(bg)) return false;
    }
    return true;
  };
  const els = [];
  for (const el of document.querySelectorAll('body *')) {
    if (el.closest('.side, [hidden], template, script, style, svg, .pop, dialog:not([open])')) continue;
    const own = [...el.childNodes].some(n => n.nodeType === 3 && n.textContent.trim());
    if (!own) continue;
    const cs = getComputedStyle(el);
    if (cs.visibility === 'hidden' || cs.display === 'none' || +cs.opacity === 0) continue;
    const range = document.createRange(); range.selectNodeContents(el);
    for (const r0 of range.getClientRects()) {
      const r = clip(el, r0);
      if (!r || r.width < 2 || r.height < 2) continue;
      if (r.bottom < 0 || r.top > innerHeight || r.right < 0 || r.left > innerWidth) continue;
      els.push({el, r});
    }
  }
  const bad = [];
  for (let i = 0; i < els.length; i++) for (let j = i + 1; j < els.length; j++) {
    const a = els[i], b = els[j];
    if (a.el === b.el || a.el.contains(b.el) || b.el.contains(a.el)) continue;
    const w = Math.min(a.r.right, b.r.right) - Math.max(a.r.left, b.r.left);
    const h = Math.min(a.r.bottom, b.r.bottom) - Math.max(a.r.top, b.r.top);
    if (w > 3 && h > 3 && bothVisible(a.el, b.el, (Math.max(a.r.left, b.r.left) + Math.min(a.r.right, b.r.right)) / 2,
        (Math.max(a.r.top, b.r.top) + Math.min(a.r.bottom, b.r.bottom)) / 2)) bad.push([a.el.textContent.trim().slice(0, 50), b.el.textContent.trim().slice(0, 50), Math.round(a.r.top)]);
    if (bad.length > 20) return bad;
  }
  return bad;
}"""

fails = 0
with sync_playwright() as p:
    b = p.chromium.launch(executable_path=chromium_path())
    for size, (w, h) in {"desk": (1440, 900), "phone": (390, 844)}.items():
        ctx = b.new_context(viewport={"width": w, "height": h})
        if os.environ.get("PE_COOKIE"):  # NAME=VALUE login cookie for a password-protected hub
            n, v = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(os.environ["PE_COOKIE"]).split("=", 1)
            ctx.add_cookies([{"name": n, "value": v, "url": url}])
        page = ctx.new_page()
        for path in paths:
            page.goto(url + path)
            try:
                page.wait_for_selector("[data-phx-main].phx-connected", timeout=15000)
            except Exception:
                pass
            page.wait_for_timeout(2500)
            name = path.strip("/").replace("/", "_") or "home"
            page.screenshot(path=f"{out}/{name}-{size}.png")
            bad = page.evaluate(JS)
            raw = page.evaluate("() => (document.body.innerText.match(/%\\{\"[^\\n]{0,60}/g) || []).slice(0, 5)")
            ok = not bad and not raw
            fails += 0 if ok else 1
            print(("PASS " if ok else "FAIL ") + f"{path} {size}: {len(bad)} overlaps, {len(raw)} raw terms")
            for x in bad[:8]:
                print("   overlap:", x)
            for x in raw:
                print("   raw:", x)
        page.close()
    b.close()
sys.exit(1 if fails else 0)
