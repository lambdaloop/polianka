#!/usr/bin/env python3
"""Live UI checks on a session page (default: the jcode manager).

usage: live_ui_check.py URL OUT_DIR [--cookie NAME=VALUE] [--session NID]

checks
  notes:     no user bubble starts with a hub notice ("[polianka", "✔ x complete", "[from ")
  toolcard:  clicking the name of a hub_spawn / hub_send / hub_action row opens the card popup
             (hub_spawn and hub_send cards link to a session)
  phone:     at 390 px every open card's option buttons are inside the viewport
Writes OUT_DIR/result.json and screenshots; exit 1 if any check fails.
"""
import json, os, sys, time
from playwright.sync_api import sync_playwright

sys.path.insert(0, "/groups/karashchuk/home/karashchukl/projects/pi/polianka/scripts/shots")
try:
    from shots import chromium_path
except Exception:
    chromium_path = lambda: None

args = sys.argv[1:]
url, out = args[0].rstrip("/"), args[1]
cookie = args[args.index("--cookie") + 1] if "--cookie" in args else os.environ.get("PE_COOKIE")
cookie = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(cookie)  # bare value from hub_view_cookie is fine
nid = args[args.index("--session") + 1] if "--session" in args else "s_01M7XDFDD3FF5A5NW29M42GZD0"
os.makedirs(out, exist_ok=True)
res = {"url": url, "session": nid, "checks": {}}


def ok(name, passed, **kw):
    res["checks"][name] = dict(passed=bool(passed), **kw)
    print(("PASS " if passed else "FAIL ") + name, json.dumps(kw)[:400])


def load_all(page, rounds=6):
    for _ in range(rounds):
        b = page.query_selector("button:has-text('Load earlier'), [phx-click='older']")
        if not b or not b.is_visible():
            break
        b.click()
        page.wait_for_timeout(1500)


with sync_playwright() as p:
    br = p.chromium.launch(executable_path=chromium_path() or None)
    ctx = br.new_context(viewport={"width": 1440, "height": 900})
    if cookie:
        n, v = cookie.split("=", 1)
        host = url.split("//", 1)[1].split("/", 1)[0].split(":")[0]
        ctx.add_cookies([{"name": n, "value": v, "domain": host, "path": "/"}])
    page = ctx.new_page()
    page.goto(f"{url}/n/{nid}", wait_until="networkidle")
    page.wait_for_timeout(2500)
    load_all(page)

    bad = page.evaluate("""() => [...document.querySelectorAll('.entry.user .bubble')].map(b => b.innerText.trim())
        .filter(t => /^(\\[polianka|✔ \\S+ complete|↺ \\S+ reopened|\\[from )/u.test(t)).map(t => t.slice(0, 120))""")
    notes = page.evaluate("() => document.querySelectorAll('.entry.hnotes .mnr, .entry.hnotes [class*=mnr]').length")
    ok("notes", not bad, user_bubbles_with_notices=bad[:10], hub_notes=notes)
    page.screenshot(path=f"{out}/manager-desk.png")

    for tool in ["hub_spawn", "hub_send", "hub_action"]:
        rows = page.query_selector_all(f".entry.tool .tpop:has(.tname:text-is('{tool}'))")
        if not rows:
            ok(f"toolcard_{tool}", tool == "hub_action", note="no row of this tool on the page")
            continue
        r = rows[-1]
        r.scroll_into_view_if_needed()
        r.click()
        try:
            page.wait_for_selector("dialog#sc-pop[open] .sc-pop:not(.sc-loading), dialog#sc-pop[open] .tc-card", timeout=8000)
            page.wait_for_timeout(500)
            html = page.inner_html("dialog#sc-pop")
            link = page.query_selector("dialog#sc-pop a[href^='/n/']")
            page.screenshot(path=f"{out}/card-{tool}.png")
            need_link = tool in ("hub_spawn", "hub_send")
            ok(f"toolcard_{tool}", (link is not None) or not need_link, session_link=link.get_attribute("href") if link else None,
               chars=len(html), err="Could not load" in html)
        except Exception as e:
            page.screenshot(path=f"{out}/card-{tool}-fail.png")
            ok(f"toolcard_{tool}", False, error=str(e)[:200])
        page.keyboard.press("Escape")
        page.wait_for_timeout(300)

    ph = br.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True)
    if cookie:
        ph.add_cookies(ctx.cookies())
    pp = ph.new_page()
    pp.goto(f"{url}/n/{nid}", wait_until="networkidle")
    pp.wait_for_timeout(2500)
    hidden = pp.evaluate("""() => { const W = window.innerWidth; const bad = [];
        for (const c of document.querySelectorAll('.card.ask, .pcard, [data-pc^="ask:"]')) {
          for (const b of c.querySelectorAll('button')) { const r = b.getBoundingClientRect();
            if (r.width > 0 && (r.left < -1 || r.right > W + 1)) bad.push((b.innerText || b.title || '?').slice(0, 30) + ' @' + Math.round(r.left) + '..' + Math.round(r.right)); } }
        return {bad, cards: document.querySelectorAll('.card.ask, .pcard, [data-pc^="ask:"]').length, width: W,
                hscroll: document.documentElement.scrollWidth > W + 1}; }""")
    pp.screenshot(path=f"{out}/manager-phone.png", full_page=False)
    ok("phone", not hidden["bad"] and not hidden["hscroll"], **hidden)
    br.close()

res["passed"] = all(c["passed"] for c in res["checks"].values())
json.dump(res, open(f"{out}/result.json", "w"), indent=1)
sys.exit(0 if res["passed"] else 1)
