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
  for (const i of document.images) { i.loading = 'eager'; }
  for (let y = 0; y < document.body.scrollHeight; y += 600) { window.scrollTo(0, y); await new Promise(r => setTimeout(r, 60)); }
  await Promise.all([...document.images].map(i => i.complete ? 0 : new Promise(r => { i.onload = i.onerror = r; setTimeout(r, 8000); })));
  await new Promise(r => setTimeout(r, 300));
  const broken = [...document.images].filter(i => i.complete && i.naturalWidth === 0).map(i => i.currentSrc || i.src);
  return {images: document.images.length, broken, missing: document.querySelectorAll('.f-miss').length};
}"""


def main(argv):
    cookie = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(os.environ.get("PE_COOKIE"))
    if "--cookie" in argv:
        k = argv.index("--cookie")
        cookie = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(argv[k + 1])
        argv = argv[:k] + argv[k + 2:]
    base, paths = argv[0].rstrip("/"), argv[1:]
    bad = 0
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
            pg.goto(base + path, wait_until="networkidle", timeout=60000)
            r = pg.evaluate(JS)
            n = len(r["broken"]) + r["missing"]
            bad += n
            print(("PASS" if n == 0 else "FAIL"), path, json.dumps({"images": r["images"], "broken": len(r["broken"]), "placeholders": r["missing"], "examples": r["broken"][:3]}))
            pg.close()
        b.close()
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
