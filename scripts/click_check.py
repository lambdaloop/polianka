"""Click every JS-driven control of the hub pages and assert a visible effect (dead-click finder).

usage: click_check.py BASE_URL [--cookie NAME=VALUE] [--session NID] [--topic TID] [--actions]

Opens each "..." menu (sidebar rows, sidebar More, session header, topic header) and clicks an item,
and clicks the other JS controls (theme, filter, tree toggles, drawer, jobs/access/view/cost chips,
model picker, transcript <details>, lightbox, attach). Every check states what it expects: a menu or
popover opened, a LiveView event pushed, a request sent, a class toggled. JS console errors fail.

By default only harmless menu items are clicked (Clear queue, Close, "Mark complete…" which just opens
the dialog). --actions also clicks Pause (still reversible). Prints PASS/FAIL/SKIP per check and exits 1
when anything failed.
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

# counts DOM mutations and LiveView pushes (ws frames carrying an "event") so a check can tell a dead click
INIT = """
(() => {
  window.__mut = 0; window.__ws = 0; window.__wsev = [];
  new MutationObserver(ms => { window.__mut += ms.length; }).observe(document, {subtree: true, childList: true, attributes: true, characterData: true});
  const send = WebSocket.prototype.send;
  WebSocket.prototype.send = function (d) {
    try { if (typeof d === 'string' && d.indexOf('"event"') >= 0) { window.__ws++; const m = JSON.parse(d); if (m[4] && m[4].event) window.__wsev.push(m[4].event); } } catch (e) {}
    return send.apply(this, arguments);
  };
})();
"""

RESULTS = []
ERRORS = []


def rec(status, name, detail=""):
    RESULTS.append((status, name, detail))
    print(f"{status:4} {name}{(' · ' + detail) if detail else ''}", flush=True)


def counters(pg):
    return pg.evaluate("() => ({mut: window.__mut || 0, ws: window.__ws || 0, ev: (window.__wsev || []).slice(-1)[0] || null})")


class Check:
    def __init__(self, pg, reqs):
        self.pg, self.reqs = pg, reqs

    def click(self, name, sel, expect=None, *, nth=0, force=False, button="left", wait=900, need_push=False, root=None):
        """Click `sel` (nth match, visible ones first); `expect(pg) -> bool|str` decides. Without
        `expect`, any LiveView push / request / navigation counts as an effect (DOM noise does not)."""
        pg = self.pg
        loc = (root or pg).locator(sel)
        n = loc.count()
        if n == 0:
            return rec("SKIP", name, f"no {sel} on {urlparse(pg.url).path}")
        vis = [i for i in range(n) if loc.nth(i).is_visible()]
        el = loc.nth(vis[nth] if len(vis) > nth else min(nth, n - 1))
        before, r0, url0, e0 = counters(pg), len(self.reqs), pg.url, len(ERRORS)
        try:
            el.scroll_into_view_if_needed(timeout=2000)
            el.click(timeout=3000, force=force or not el.is_visible(), button=button)
        except Exception as ex:  # noqa: BLE001
            return rec("FAIL", name, f"click failed: {str(ex).splitlines()[0][:160]}")
        pg.wait_for_timeout(wait)
        try:
            after = counters(pg)
        except Exception:  # navigated away: counters reset
            after = {"mut": 0, "ws": 0, "ev": None}
        pushed = after["ws"] > before["ws"] or len(self.reqs) > r0 or pg.url != url0
        errs = ERRORS[e0:]
        if errs:
            return rec("FAIL", name, f"JS error: {errs[0][:160]}")
        if need_push and not pushed:
            return rec("FAIL", name, "no event pushed / request sent")
        if expect is not None:
            try:
                ok = expect(pg)
            except Exception as ex:  # noqa: BLE001
                ok = f"expect raised {ex}"
            if ok is True:
                return rec("PASS", name, f"event {after['ev']}" if after["ws"] > before["ws"] else "")
            return rec("FAIL", name, ok if isinstance(ok, str) else "no visible effect")
        if pushed:
            return rec("PASS", name, f"event {after['ev']}" if after["ws"] > before["ws"] else "request/navigation")
        return rec("FAIL", name, "dead click: no event, request or navigation")


def visible(sel):
    return lambda pg: pg.locator(sel).first.is_visible() or f"{sel} not visible"


# a harmless server round-trip on the home page that re-renders the LiveView (show completed on, then off)
HOME_PATCH = """() => { const m = document.querySelector('[data-phx-main]'); if (!m || !window.liveSocket) return;
  for (const on of [true, false]) liveSocket.execJS(m, JSON.stringify([["push", {event: "home_done", value: {on}}]])); }"""


def held(expect, item=None, ms=1500, nudge=None):
    """`expect` holds right after the click AND still after `ms` (meanwhile LiveView patches land and a
    phx:page-loading-stop is fired, which runs modal.js releaseStuck): catches menus and dialogs that open and then
    close by themselves. With `item`, the first visible match must also be the topmost element at its centre
    (really clickable, not covered or inert)."""
    def f(pg):
        ok = expect(pg)
        if ok is not True:
            return ok
        pg.evaluate("window.dispatchEvent(new Event('phx:page-loading-stop'))")
        if nudge:  # JS forcing a real LiveView patch while the menu is open
            pg.evaluate(nudge)
        pg.wait_for_timeout(ms)
        ok = expect(pg)
        if ok is not True:
            return f"closed by itself within {ms} ms ({ok})"
        if item:
            hit = pg.evaluate("""s => { const e = [...document.querySelectorAll(s)].find(x => x.offsetParent !== null || x.getClientRects().length);
                if (!e) return 'no item ' + s; const r = e.getBoundingClientRect();
                const t = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
                return (t && (t === e || e.contains(t) || t.contains(e))) ? true : 'item covered by ' + (t ? t.tagName + '.' + t.className : 'nothing'); }""", item)
            if hit is not True:
                return hit
        return True
    return f


def gone(sel):
    return lambda pg: pg.locator(sel).count() == 0 or not pg.locator(sel).first.is_visible() or f"{sel} still visible"


def closed_or_error(sel="dialog.smenu[open]"):
    """The action ran: the sheet closed, or it stayed open showing the server's error (e.g. topic offline)."""
    def f(pg):
        if pg.locator(sel).count() == 0 or not pg.locator(sel).first.is_visible():
            return True
        w = pg.locator(f"{sel} .warn")
        if w.count() and w.first.is_visible():
            print(f"  note: action answered with an error: {w.first.inner_text()[:120]}")
            return True
        return f"{sel} still visible, no error shown"
    return f


def close_sheet(pg):
    b = pg.locator("dialog.smenu[open] [data-dlg-close]")
    if b.count() and b.first.is_visible():
        b.first.click()
        pg.wait_for_timeout(500)


def attr_changed(sel, attr, old):
    return lambda pg: pg.evaluate("([s,a]) => { const e = document.querySelector(s); return e && e.getAttribute(a); }", [sel, attr]) != old or f"{sel}[{attr}] unchanged"


def get_attr(pg, sel, attr):
    return pg.evaluate("([s,a]) => { const e = document.querySelector(s); return e && e.getAttribute(a); }", [sel, attr])


def menu_item(c, pg, opener, opener_name, item_text, expect_after, *, button="left"):
    """Open a ⋯ menu, check it is shown, click `item_text` in it."""
    c.click(f"{opener_name}: opens", opener, held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"), button=button)
    if not pg.locator("dialog.smenu[open]").first.is_visible():
        return rec("SKIP", f"{opener_name}: {item_text}", "menu did not open")
    item = pg.locator("dialog.smenu[open] .smenu-list").get_by_text(item_text, exact=False)
    if item.count() == 0:
        rec("SKIP", f"{opener_name}: {item_text}", "item not offered for this session")
        c.click(f"{opener_name}: Close", "dialog.smenu[open] [data-dlg-close]", gone("dialog.smenu[open]"))
        return
    c.click(f"{opener_name}: {item_text}", "dialog.smenu[open] .smenu-list >> text=" + item_text, expect_after, need_push=True)


def main(argv):
    opts = {"cookie": os.environ.get("PE_COOKIE") or None, "session": None, "topic": None, "actions": False}
    args = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("--cookie", "--session", "--topic"):
            opts[a[2:]] = argv[i + 1]
            i += 2
        elif a == "--actions":
            opts["actions"] = True
            i += 1
        else:
            args.append(a)
            i += 1
    if not args:
        print(__doc__)
        return 2
    base = args[0].rstrip("/")
    with sync_playwright() as p:
        kw = {"headless": True}
        if chromium_path:
            try:
                kw["executable_path"] = chromium_path()
            except Exception:
                pass
        b = p.chromium.launch(**kw)
        ctx = b.new_context(viewport={"width": 1440, "height": 900})
        ctx.add_init_script(INIT)
        opts["cookie"] = (lambda c: c if (not c or "=" in c) else "_polianka_elixir=" + c)(opts["cookie"])
        if opts["cookie"]:
            name, val = opts["cookie"].split("=", 1)
            ctx.add_cookies([{"name": name, "value": val, "domain": urlparse(base).hostname, "path": "/"}])
        pg = ctx.new_page()
        reqs = []
        pg.on("request", lambda r: reqs.append(r.url) if r.resource_type in ("fetch", "xhr", "document") else None)
        pg.on("pageerror", lambda e: ERRORS.append(f"pageerror {e}"))
        pg.on("console", lambda m: ERRORS.append(f"console {m.text}") if m.type == "error" and "favicon" not in m.text else None)
        pg.on("dialog", lambda d: d.dismiss())  # data-confirm: never confirm a destructive item
        c = Check(pg, reqs)

        def goto(path):
            pg.goto(base + path, wait_until="networkidle", timeout=60000)
            try:
                pg.wait_for_selector("[data-phx-main].phx-connected, .phx-connected", timeout=10000)
            except Exception:
                rec("FAIL", f"{path}: LiveView connected", "no .phx-connected")
            pg.wait_for_timeout(1200)  # sidebar fill (:side_reload)

        # ---------------------------------------------------------------- home + sidebar
        goto("/")
        if "/login" in pg.url:
            rec("FAIL", "login", "redirected to /login (pass --cookie or use an autologin node)")
            return 1
        c.click("sidebar More menu", "#more-menu > summary", held(lambda pg: pg.evaluate("document.getElementById('more-menu').open") or "details not open", "#more-menu .menu-pop a", nudge=HOME_PATCH))
        c.click("sidebar More menu closes on outside click", "main", lambda pg: not pg.evaluate("document.getElementById('more-menu').open") or "still open", force=True)
        if pg.locator("#decisions > summary").count():
            c.click("decisions popover stays open", "#decisions > summary", held(lambda pg: pg.evaluate("document.getElementById('decisions').open") or "details not open", "#decisions[open] a, #decisions[open] button"))
            c.click("decisions closes on outside click", "main", lambda pg: not pg.evaluate("document.getElementById('decisions').open") or "still open", force=True)
        th = get_attr(pg, "html", "data-theme")
        c.click("theme toggle", "#theme-btn", attr_changed("html", "data-theme", th))
        c.click("theme toggle back", "#theme-btn", lambda pg: get_attr(pg, "html", "data-theme") == th or "not restored")
        if pg.locator("#side-filter").count():
            fp = get_attr(pg, "#side-filter", "aria-pressed")
            c.click("sidebar needs-only filter", "#side-filter", attr_changed("#side-filter", "aria-pressed", fp))
            c.click("sidebar needs-only filter off", "#side-filter", attr_changed("#side-filter", "aria-pressed", get_attr(pg, "#side-filter", "aria-pressed")))
        key = pg.evaluate("(() => { const n = document.querySelector('#side .sb-node.has-kids'); return n && n.dataset.key; })()")
        if key:
            was = pg.evaluate("k => document.querySelector(`#side .sb-node[data-key='${k}']`).classList.contains('collapsed')", key)
            c.click("sidebar tree twisty", f"#side .sb-node[data-key='{key}'] > .sb-row > .tw",
                    lambda pg: pg.evaluate("k => document.querySelector(`#side .sb-node[data-key='${k}']`).classList.contains('collapsed')", key) != was or "collapsed unchanged", force=True)
            c.click("sidebar tree twisty back", f"#side .sb-node[data-key='{key}'] > .sb-row > .tw",
                    lambda pg: pg.evaluate("k => document.querySelector(`#side .sb-node[data-key='${k}']`).classList.contains('collapsed')", key) == was or "not restored", force=True)
        if pg.locator("[data-done-toggle]").count():
            t0 = pg.locator("[data-done-toggle]").first.text_content()
            c.click("sidebar show completed", "[data-done-toggle]", lambda pg: pg.locator("[data-done-toggle]").first.text_content() != t0 or "label unchanged", force=True)
            c.click("sidebar hide completed", "[data-done-toggle]", lambda pg: pg.locator("[data-done-toggle]").first.text_content() == t0 or "label not restored", force=True)
        if pg.locator(".ht-tw").count():
            c.click("home tree twisty", ".ht-tw", None, force=True, wait=400) if False else None
            o0 = pg.evaluate("document.querySelector('.ht-tw').closest('.ht-node').classList.contains('open')")
            c.click("home tree twisty", ".ht-tw", lambda pg: pg.evaluate("document.querySelector('.ht-tw').closest('.ht-node').classList.contains('open')") != o0 or "open unchanged", force=True)
        if pg.locator("[data-done-all]").count():
            d0 = get_attr(pg, "[data-done-all]", "aria-pressed")
            c.click("home show completed", "[data-done-all]", attr_changed("[data-done-all]", "aria-pressed", d0))
        c.click("sidebar jobs marker", "#side [data-jobs-pop]", held(visible("dialog#jobs-dlg[open], dialog[open]")), force=True)
        pg.keyboard.press("Escape")
        # sidebar session row ⋯ (hover-revealed), then right-click on a row
        menu_item(c, pg, "#side .sb-sess > .sb-row > .sb-more", "sidebar ⋯", "Clear queue", closed_or_error())
        close_sheet(pg)
        c.click("sidebar ⋯ (2nd row): opens", "#side .sb-sess > .sb-row > .sb-more", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"), nth=1)
        c.click("sidebar ⋯: Mark complete… opens dialog", "dialog.smenu[open] .smenu-list >> text=Mark complete", held(visible("dialog.cdlg[open]:not(.smenu)"), "dialog.cdlg[open]:not(.smenu) button"), need_push=True)
        c.click("complete dialog: Cancel/Close", "dialog.cdlg[open] [data-dlg-close], dialog.cdlg[open] button:has-text('Cancel')", gone("dialog.cdlg[open]"))
        c.click("sidebar row right-click opens menu", "#side .sb-sess > .sb-row > .lbl", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"), button="right")
        c.click("sidebar ⋯: Close", "dialog.smenu[open] [data-dlg-close]", gone("dialog.smenu[open]"))

        # ---------------------------------------------------------------- session page
        nid = opts["session"] or pg.evaluate("""(() => { for (const a of document.querySelectorAll('#side .sb-sess:not(.sb-done) > .sb-row > .lbl')) return a.getAttribute('href').split('/')[2]; return null; })()""")
        if not nid:
            rec("SKIP", "session page", "no session in the sidebar")
        else:
            goto(f"/n/{nid}")
            menu_item(c, pg, "button[aria-label='Session menu']", "session ⋯", "Clear queue", closed_or_error())
            close_sheet(pg)
            c.click("session ⋯: reopens", "button[aria-label='Session menu']", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"))
            if opts["actions"] and pg.locator("dialog.smenu[open] .smenu-list >> text=Pause").count():
                c.click("session ⋯: Pause", "dialog.smenu[open] .smenu-list >> text=Pause", gone("dialog.smenu[open]"), need_push=True)
                c.click("session ⋯: reopens", "button[aria-label='Session menu']", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"))
            c.click("session ⋯: Mark complete… opens dialog", "dialog.smenu[open] .smenu-list >> text=Mark complete", held(visible("dialog.cdlg[open]:not(.smenu)"), "dialog.cdlg[open]:not(.smenu) button"), need_push=True)
            c.click("complete dialog: Cancel/Close", "dialog.cdlg[open] [data-dlg-close], dialog.cdlg[open] button:has-text('Cancel')", gone("dialog.cdlg[open]"))
            c.click("session ⋯: opens again after Close", "button[aria-label='Session menu']", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"))
            pg.keyboard.press("Escape")
            pg.wait_for_timeout(400)
            c.click("session ⋯: Esc closed it (reopen works)", "button[aria-label='Session menu']", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"))
            c.click("session ⋯: Close", "dialog.smenu[open] [data-dlg-close]", gone("dialog.smenu[open]"))
            # model / thinking picker
            c.click("model picker opens + lists", ".composer .modelsel > summary",
                    held(lambda pg: (pg.evaluate("document.querySelector('.composer .modelsel').open") and pg.wait_for_selector(".composer .modelsel form[data-mp], .composer .modelsel .warn", timeout=4000) is not None) or "not open / no list"), wait=1500)
            if pg.locator(".composer .modelsel form[data-mp]").count():
                c.click("model picker stays open on select", ".composer .modelsel select[data-mp-think]",
                        lambda pg: pg.evaluate("document.querySelector('.composer .modelsel').open") or "closed itself")
                pg.keyboard.press("Escape")
            c.click("model picker closes on outside click", ".tx", lambda pg: not pg.evaluate("(document.querySelector('.composer .modelsel')||{}).open") or "still open", force=True)
            c.click("access chip", ".shead .chip.acc", visible(".accpop:not(:empty), .chpop.apop:not([hidden]), dialog.acc-dlg[open]"))
            pg.keyboard.press("Escape")
            if pg.locator(".shead .chip.view").count():
                c.click("view filter chip", ".shead .chip.view", visible(".chpop.vpop:not([hidden])"))
                if not pg.locator(".chpop.vpop:not([hidden])").count():
                    pg.locator(".shead .chip.view").first.click()
                c.click("view filter: Messages only", ".chpop.vpop [data-txf-k='msgs']",
                        lambda pg: pg.evaluate("document.documentElement.dataset.txf") == "msgs" or "filter not applied")
                pg.locator(".shead .chip.view").first.click()
                pg.wait_for_timeout(200)
                c.click("view filter: Everything", ".chpop.vpop [data-txf-k='all']",
                        lambda pg: pg.evaluate("document.documentElement.dataset.txf") in ("all", None) or "filter not reset")
                c.click("view popover closes outside", ".tx", gone(".chpop.vpop:not([hidden])"), force=True)
            else:
                rec("SKIP", "view filter chip", "not on this page")
            c.click("cost chip", ".shead button.cost", visible(".chpop.cpop:not([hidden])"))
            pg.keyboard.press("Escape")
            c.click("session jobs chip", ".shead [data-jobs-pop]", held(visible("dialog[open]")))
            pg.keyboard.press("Escape")
            if pg.locator(".tx details.entry > summary").count():
                # the first *visible* one: mark it so the check reads the same element it clicked
                o = pg.evaluate("(() => { const d = [...document.querySelectorAll('.tx details.entry')].find(e => { const s = e.querySelector(':scope > summary'); return s && s.getBoundingClientRect().height > 0; }); if (!d) return null; window.__ccd = d; d.querySelector(':scope > summary').dataset.cc = '1'; return d.open; })()")
                c.click("transcript details expand", ".tx details.entry > summary[data-cc]",
                        lambda pg: pg.evaluate("window.__ccd.open") != o or "open unchanged")
                pg.wait_for_timeout(1200)
                rec("PASS" if pg.evaluate("window.__ccd.open") != o else "FAIL",
                    "transcript details stay toggled across updates", "")
            c.click("lightbox", ".tx a[data-lightbox]", visible("dialog.lightbox[open]"))
            pg.keyboard.press("Escape")
            # attach: a file chooser must open
            if pg.locator(".composer label.attach").count():
                try:
                    with pg.expect_file_chooser(timeout=3000):
                        pg.locator(".composer label.attach").first.click()
                    rec("PASS", "composer attach opens file chooser")
                except Exception as ex:  # noqa: BLE001
                    rec("FAIL", "composer attach opens file chooser", str(ex).splitlines()[0][:120])
            c.click("load earlier", "[data-load-older]", None)
            # narrow screen: drawer
            pg.set_viewport_size({"width": 420, "height": 860})
            pg.wait_for_timeout(300)
            c.click("drawer opens (phone)", "#drawer-btn", lambda pg: pg.evaluate("document.body.classList.contains('drawer-open')") or "no drawer-open")
            c.click("drawer closes (phone)", "[data-drawer-close]", lambda pg: not pg.evaluate("document.body.classList.contains('drawer-open')") or "still open", force=True)
            pg.set_viewport_size({"width": 1440, "height": 900})

        # ---------------------------------------------------------------- topic (manager) page
        tid = opts["topic"] or pg.evaluate("""(() => { const a = document.querySelector('#side .sb-topic .sb-row.topic > .lbl'); return a && a.getAttribute('href').split('/')[2]; })()""")
        if tid:
            goto(f"/t/{tid}")
            c.click("topic ⋯: opens", "button[aria-label='Session menu']", held(visible("dialog.smenu[open]"), "dialog.smenu[open] .smenu-list button, dialog.smenu[open] [data-dlg-close]"))
            if pg.locator("dialog.smenu[open] .smenu-list >> text=Rename topic").count():
                c.click("topic ⋯: Rename topic… shows field", "dialog.smenu[open] .smenu-list >> text=Rename topic", visible("dialog.smenu[open] form.rename-f input"), need_push=True)
            c.click("topic ⋯: Close", "dialog.smenu[open] [data-dlg-close]", gone("dialog.smenu[open]"))
            c.click("topic rail toggle", "[data-rail-toggle]", None)
            c.click("sidebar More (topic section)", "#more-menu > summary", held(visible("#more-menu .menu-pop a[href$='/results']"), "#more-menu .menu-pop a"))
        else:
            rec("SKIP", "topic page", "no topic in the sidebar")

        b.close()
    n_fail = sum(1 for s, *_ in RESULTS if s == "FAIL")
    print(json.dumps({"pass": sum(1 for s, *_ in RESULTS if s == "PASS"), "fail": n_fail, "skip": sum(1 for s, *_ in RESULTS if s == "SKIP"), "js_errors": ERRORS[:5]}))
    return 1 if n_fail else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
