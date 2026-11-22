#!/usr/bin/env python3
"""Mark a session complete from the sidebar ⋯ menu, then check the page still takes clicks and typing.

Regression check for "after marking a session as complete I can't interact with the UI" (a modal <dialog>
that lost `open` or was hidden without close() kept the whole page inert).

usage: complete_check.py URL [--cookie NAME=VALUE] [--session NID]  (run with the polianka hub pixi python)
Exit 0 when every step passes. Only use against a throwaway node: it really marks a session complete.
"""
import sys, argparse
sys.path.insert(0, "/groups/karashchuk/home/karashchukl/projects/pi/polianka/scripts")
from shots import chromium_path
from playwright.sync_api import sync_playwright


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("url")
    ap.add_argument("--cookie")
    ap.add_argument("--session", help="page to open (the manager); the 2nd sidebar session row is completed")
    a = ap.parse_args()
    base = a.url.rstrip("/")
    fails = 0

    def step(name, ok, detail=""):
        nonlocal fails
        print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail and not ok else ""))
        fails += 0 if ok else 1

    with sync_playwright() as p:
        b = p.chromium.launch(executable_path=chromium_path())
        ctx = b.new_context(viewport={"width": 1440, "height": 900})
        if a.cookie:
            n, v = a.cookie.split("=", 1)
            host = base.split("//", 1)[1].split("/")[0].split(":")[0]
            ctx.add_cookies([{"name": n, "value": v, "domain": host, "path": "/"}])
        pg = ctx.new_page()
        errs = []
        pg.on("pageerror", lambda e: errs.append(str(e)))
        pg.goto(base + (f"/n/{a.session}" if a.session else "/"), wait_until="networkidle")
        pg.wait_for_selector("[data-phx-main].phx-connected, .phx-connected", timeout=15000)
        rows = pg.locator("#side .sb-sess > .sb-row > .sb-more")
        step("sidebar has session rows", rows.count() >= 2, f"{rows.count()} rows")
        rows.nth(1).click(force=True)
        pg.wait_for_selector("dialog.smenu[open]", timeout=5000)
        pg.locator("dialog.smenu[open] .smenu-list >> text=Mark complete").first.click()
        pg.wait_for_selector("dialog.cdlg[open]:not(.smenu)", timeout=5000)
        step("complete dialog opens", True)
        pg.locator("dialog.cdlg[open]:not(.smenu) button[type=submit]").click()
        pg.wait_for_timeout(1500)
        modal = pg.evaluate("() => !!document.querySelector(':modal')")
        step("no modal left after submit", not modal, "a dialog is still modal")
        # the composer must take focus and text
        ta = pg.locator("textarea").first
        try:
            ta.click(timeout=3000)
            ta.type("still alive", timeout=3000)
            step("composer takes typing", "still alive" in (ta.input_value() or ""), "text not typed")
        except Exception as e:
            step("composer takes typing", False, str(e)[:160])
        try:
            rows.nth(0).click(timeout=3000, trial=True)
            step("sidebar still clickable", True)
        except Exception as e:
            step("sidebar still clickable", False, str(e)[:160])
        step("no page errors", not errs, "; ".join(errs)[:200])
        b.close()
    print("RESULT", "PASS" if fails == 0 else f"FAIL {fails}")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
