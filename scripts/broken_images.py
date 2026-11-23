"""Count broken images on hub pages with a headless browser.

usage: broken_images.py BASE_URL PATH... [--cookie NAME=VALUE]
An image is broken when it finished loading with naturalWidth 0, or the page swapped it for the
"figure unavailable" placeholder (span.f-miss). Lazy images are forced to load by scrolling.
Prints one line per page and exits 1 when any page has a broken image.
"""
import os
import json
import sys
from urllib.parse import urlparse

sys.path.insert(0, "/groups/karashchuk/home/karashchukl/projects/pi/polianka/scripts")
from playwright.sync_api import sync_playwright  # noqa: E402

try:
    from shots import chromium_path  # type: ignore
except Exception:  # pragma: no cover
    chromium_path = None

JS = """async () => {
  const card = el => { const c = el.closest('[data-id]'); return c ? c.getAttribute('data-id') : null; };
  const seen = [...document.querySelectorAll('img')].map(i => ({el: i, card: card(i), url: i.getAttribute('src')}));
  for (const i of document.images) { i.loading = 'eager'; }
  for (let y = 0; y < document.body.scrollHeight; y += 600) { window.scrollTo(0, y); await new Promise(r => setTimeout(r, 60)); }
  await Promise.all([...document.images].map(i => i.complete ? 0 : new Promise(r => { i.onload = i.onerror = r; setTimeout(r, 8000); })));
  await new Promise(r => setTimeout(r, 300));
  const broken = [...document.images].filter(i => i.complete && i.naturalWidth === 0).map(i => ({card: card(i), url: i.currentSrc || i.src}));
  // placeholders: imgs swapped out by the page's onerror (their src is taken from the snapshot)
  const gone = seen.filter(x => !x.el.isConnected).map(x => ({card: x.card, url: x.url}));
  const marked = [...document.querySelectorAll('.f-miss[data-src]')].map(m => ({card: card(m), url: m.getAttribute('data-src')}));
  const nmiss = document.querySelectorAll('.f-miss').length;
  const missing = gone.length >= nmiss ? gone : gone.concat(marked).concat(Array(Math.max(0, nmiss - gone.length - marked.length)).fill({card: null, url: null}));
  return {images: document.images.length, broken, missing, failed: window.__failedImgs || []};
}"""


def main(argv):
    cookie = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(os.environ.get("PE_COOKIE"))
    if "--cookie" in argv:
        k = argv.index("--cookie")
        cookie = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(argv[k + 1])
        argv = argv[:k] + argv[k + 2:]
    base, paths = argv[0].rstrip("/"), argv[1:]
    bad = 0

    def status(url):
        import subprocess
        cmd = ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", url]
        if cookie:
            cmd[1:1] = ["-b", cookie]  # passed on argv only, never written anywhere
        return subprocess.run(cmd, capture_output=True, text=True).stdout
    with sync_playwright() as p:
        kw = {"headless": True}
        if chromium_path:
            try:
                kw["executable_path"] = chromium_path()
            except Exception:
                pass
        b = p.chromium.launch(**kw)
        ctx = b.new_context(viewport={"width": 1440, "height": 900})
        if cookie:
            name, val = cookie.split("=", 1)
            ctx.add_cookies([{"name": name, "value": val, "domain": urlparse(base).hostname, "path": "/"}])
        for path in paths:
            pg = ctx.new_page()
            failed = []
            pg.on("response", lambda rs, f=failed: f.append((rs.url, rs.status)) if rs.request.resource_type == "image" and rs.status >= 400 else None)
            pg.goto(base + path, wait_until="networkidle", timeout=60000)
            r = pg.evaluate(JS)
            n = len(r["broken"]) + len(r["missing"])
            bad += n
            print(("PASS" if n == 0 else "FAIL"), path, json.dumps({"images": r["images"], "broken": len(r["broken"]), "placeholders": len(r["missing"])}))
            fails = dict(failed)
            for kind, e in [("broken", x) for x in r["broken"]] + [("placeholder", x) for x in r["missing"]]:
                url = e["url"]
                if url and url.startswith("/"):
                    url = base + url
                st = fails.get(url) or (status(url) if url else "?")
                print("  ", kind, "card=%s" % e["card"], url, st)
            for url, st in failed:
                print("   failed-image-response", url, st)
            pg.close()
        b.close()
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
