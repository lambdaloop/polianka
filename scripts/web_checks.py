"""Browser checks against a running Elixir hub (autologin node), as named cases.
usage: scripts/web_checks.sh URL [NODE_ID] [TOPIC_ID] [--case NAME ...]
Cases (feature rows of the safety net): draft (11), sidebar_nav (1), popovers (2), status_line (3),
details_open (5), enter_key (7), one_selected (9), answered_fold (21).
Run by `mix test test/web/browser_checks_test.exs --include browser` on a seeded temp store, and by hand
(`pixi run -e web web-checks URL NID`) against a screenshot node before deploys that touch the pages."""
import sys
from shots import chromium_path
from playwright.sync_api import sync_playwright

args = sys.argv[1:]
only = []
while "--case" in args:
    i = args.index("--case")
    only.append(args[i + 1])
    del args[i:i + 2]
url = args[0].rstrip("/")
nid = args[1] if len(args) > 1 else "s_01M7ZQZAGA3C64HFN295PNE9GT"
text = "draft survives: model switch, reconnect, reload"
results = []


def check(name, ok, detail=""):
    results.append((name, ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))


def connected(page):
    page.wait_for_selector("[data-phx-main].phx-connected", timeout=15000)


def open_page(b, path=None, **ctx):
    page = b.new_context(**ctx).new_page()
    page.goto(f"{url}{path or '/n/' + nid}")
    connected(page)
    return page


def case_draft(b):
    page = open_page(b)
    box = page.locator(f"#msg-{nid}")
    box.fill(text)
    # 1. model switch: open the picker, change the model, apply (an offline topic answers
    # with an error notice, which still re-renders the page around the composer)
    pick = page.locator("details.modelsel").first
    if pick.count():
        pick.locator("summary").click()
        sel = page.locator("select[data-mp-model]")
        sel.wait_for(state="attached", timeout=8000)
        # the select is styled hidden behind the custom picker: submit the form itself
        applied = page.evaluate("""() => { const s = document.querySelector('select[data-mp-model]');
            if (!s || s.options.length < 2) return 'no catalog';
            s.selectedIndex = 1; s.dispatchEvent(new Event('change', {bubbles: true}));
            s.form.requestSubmit(); return s.value; }""")
        page.wait_for_timeout(1500)
        print("picker applied:", applied)
    check("draft kept after model switch", box.input_value() == text, box.input_value()[:40])

    # 2. live socket drop and rejoin
    page.evaluate("window.liveSocket.disconnect(); setTimeout(() => window.liveSocket.connect(), 300)")
    page.wait_for_timeout(2500)
    connected(page)
    check("draft kept after socket reconnect", box.input_value() == text, box.input_value()[:40])

    # 3. reload: restored from localStorage
    page.reload()
    connected(page)
    page.wait_for_timeout(500)
    check("draft restored after reload", page.locator(f"#msg-{nid}").input_value() == text)
    page.evaluate(f"localStorage.removeItem('draft:{nid}')")


def case_sidebar_nav(b):
    # row 1: with the socket paused, a click on a sidebar link still ends on that page
    page = open_page(b)
    links = page.evaluate("""() => [...document.querySelectorAll('#side a.lbl')].map(a => a.getAttribute('href')).filter(h => h !== location.pathname)""")
    check("sidebar has other session links", len(links) > 0, str(links))
    for href in links[:3]:
        page.evaluate("window.liveSocket.disconnect()")
        page.click(f'#side a.lbl[href="{href}"]')
        try:
            page.wait_for_url(f"**{href}", timeout=12000)
            ok = True
        except Exception:
            ok = False
        connected(page)
        check(f"paused-socket click lands on {href}", ok and page.url.endswith(href), page.url)
        page.goto(f"{url}/n/{nid}")
        connected(page)


def case_popovers(b):
    # row 2: the sticky header does not clip the cost popover (and the decisions popover)
    page = open_page(b, viewport={"width": 1280, "height": 800})
    page.click("button.cost")
    pop = page.locator('.chpop.cpop:not([hidden])').first
    pop.wait_for(state="visible", timeout=5000)
    r = pop.bounding_box()
    vp = page.viewport_size
    inside = r["x"] >= 0 and r["y"] >= 0 and r["x"] + r["width"] <= vp["width"] and r["y"] + r["height"] <= vp["height"]
    top = page.evaluate("""() => { const p = document.querySelector('.chpop.cpop:not([hidden])'); const r = p.getBoundingClientRect();
        const e = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2); return !!e && p.contains(e); }""")
    check("cost popover inside viewport", inside, str(r))
    check("cost popover not covered or clipped", top)
    page.keyboard.press("Escape")
    dec = page.locator("details.dec").first
    if dec.count():
        dec.locator("summary").click()
        box = page.evaluate("""() => { const d = document.querySelector('details.dec'); const p = d.querySelector(':scope > :not(summary)');
            const r = (p || d).getBoundingClientRect(); const e = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
            return {l: r.left, t: r.top, r: r.right, b: r.bottom, hit: !!e && (p || d).contains(e), w: innerWidth, h: innerHeight}; }""")
        check("decisions popover inside viewport and not clipped",
              box["l"] >= 0 and box["t"] >= 0 and box["r"] <= box["w"] and box["b"] <= box["h"] and box["hit"], str(box))


def case_status_line(b):
    # row 3: while a turn is working the status line (the composer's .cstat, now hidden by the design B CSS) and the
    # page header it replaced keep one height and one label slot, whatever the elapsed text does
    page = open_page(b)
    page.wait_for_selector(".cstat", state="attached", timeout=8000)
    hs, hh, lw = set(), set(), set()
    for _ in range(15):
        hs.add(page.evaluate("document.querySelector('.cstat').getBoundingClientRect().height"))
        hh.add(page.evaluate("document.querySelector('.shead-wrap').getBoundingClientRect().height"))
        lw.add(round(page.evaluate("document.querySelector('.cstat b').getBoundingClientRect().width")))
        page.wait_for_timeout(200)
    check("status line height is one value", len(hs) == 1, str(sorted(hs)))
    check("session header height is one value", len(hh) == 1, str(sorted(hh)))
    check("status label slot is one width", len(lw) == 1, str(sorted(lw)))


def case_details_open(b):
    # row 5: an open <details> menu stays open across LiveView patches (socket drop and rejoin re-renders the page)
    page = open_page(b)
    menu = page.locator("details.menu").first
    menu.locator("summary").click()
    check("menu opened", menu.evaluate("d => d.open"))
    page.evaluate("window.liveSocket.disconnect(); setTimeout(() => window.liveSocket.connect(), 200)")
    page.wait_for_timeout(1500)
    connected(page)
    check("menu still open after patch", page.locator("details.menu").first.evaluate("d => d.open"))


def case_enter_key(b):
    # row 7: Enter and Ctrl+Enter send, Shift+Enter is a newline; touch phones keep return as newline
    def sends(page, keys):
        page.evaluate("""() => { window.__subs = 0; const f = document.querySelector('form[phx-submit=send]');
            f.addEventListener('submit', () => { window.__subs++; }, true); }""")
        out = {}
        for name, key in keys:
            page.evaluate("window.__subs = 0")
            box = page.locator(f"#msg-{nid}")
            box.fill("hello")
            box.focus()
            page.keyboard.press(key)
            page.wait_for_timeout(300)
            out[name] = (page.evaluate("window.__subs"), box.input_value())
        return out

    d = open_page(b, viewport={"width": 1280, "height": 800})
    o = sends(d, [("enter", "Enter")])
    check("desktop Enter submits once", o["enter"][0] == 1, str(o))
    d = open_page(b, viewport={"width": 1280, "height": 800})
    o = sends(d, [("shift", "Shift+Enter")])
    check("desktop Shift+Enter is a newline, no submit", o["shift"][0] == 0 and "\n" in o["shift"][1], str(o))
    d = open_page(b, viewport={"width": 1280, "height": 800})
    o = sends(d, [("ctrl", "Control+Enter")])
    check("desktop Ctrl+Enter submits once", o["ctrl"][0] == 1, str(o))
    ph = open_page(b, viewport={"width": 390, "height": 800}, has_touch=True, is_mobile=True)
    o = sends(ph, [("enter", "Enter")])
    check("phone Enter does not submit", o["enter"][0] == 0, str(o))
    ph = open_page(b, viewport={"width": 390, "height": 800}, has_touch=True, is_mobile=True)
    o = sends(ph, [("ctrl", "Control+Enter")])
    check("phone Ctrl+Enter submits", o["ctrl"][0] == 1, str(o))
    for p in (d, ph):
        p.evaluate(f"localStorage.removeItem('draft:{nid}')")


def case_one_selected(b):
    # row 9: only the open session is selected in the sidebar; the others keep their state dots
    page = open_page(b)
    sel = page.evaluate("[...document.querySelectorAll('#side .sb-row.sess.sel')].map(r => r.querySelector('a.lbl').getAttribute('href'))")
    check("one selected session row", len(sel) == 1 and sel[0] == f"/n/{nid}", str(sel))
    others = page.evaluate("[...document.querySelectorAll('#side .sb-row:not(.sel)')].map(r => !!r.querySelector('.dot'))")
    check("other session rows keep a state dot", len(others) > 0 and all(others), str(others))


def case_answered_fold(b):
    # row 21: an answered card folds to one line with the answer at once (socket paused = server reply delayed), and stays folded on reload
    page = open_page(b)
    card = page.locator('.card.ask[data-pc^="ask:"]:has(.opts button)').first
    card.wait_for(state="attached", timeout=8000)
    aid = card.get_attribute("data-pc")
    page.evaluate("window.liveSocket.disconnect()")
    btn = card.locator(".opts button").first
    label = (btn.inner_text() or "").strip()
    btn.dispatch_event("click")
    page.wait_for_timeout(300)
    sent = page.evaluate("(a) => [...document.querySelectorAll('[data-pc=\"' + a + '\"].ask-sent')].map(c => (c.querySelector('.ask-verdict') || {}).textContent)", aid)
    check("answered card folds at once with the answer", len(sent) > 0 and all(s and label in s for s in sent), f"{sent} {label}")
    page.goto(f"{url}/n/{nid}")
    connected(page)
    page.wait_for_timeout(500)
    again = page.evaluate("(a) => [...document.querySelectorAll('[data-pc=\"' + a + '\"].ask-sent')].length", aid)
    check("answered card stays folded after reload", again > 0, str(again))


def case_topic_strip(b):
    # a tap on a topic picture opens the topic like its row does (live redirect, no page load) and marks it; at 1280 and 390 px
    for w, phone in ((1280, False), (390, True)):
        page = open_page(b, viewport={"width": w, "height": 700}, has_touch=phone)
        if phone:
            page.click("#drawer-btn")
            page.wait_for_timeout(300)
        js = page.locator("#side-strip .sj")
        check(f"strip has pictures at {w}", js.count() > 0, str(js.count()))
        key = js.first.get_attribute("data-jt")
        want = js.first.get_attribute("href")
        check(f"strip picture uses the row's live navigation at {w}", js.first.get_attribute("data-phx-link") in ("redirect", "patch"))
        page.evaluate("window.__marker = 1")
        js.first.tap() if phone else js.first.click()
        page.wait_for_timeout(800)
        hit = page.evaluate("(k) => [...document.querySelectorAll('#side-tree .sb-topic.jump-hit')].map(n => n.dataset.key)", key)
        check(f"strip tap marks its topic at {w}", hit == [key], str(hit))
        check(f"strip tap opens the topic page at {w}", page.evaluate("location.pathname") == want, page.evaluate("location.pathname"))
        check(f"strip tap is not a full page load at {w}", page.evaluate("window.__marker") == 1)
        check(f"no sideways scroll at {w}", page.evaluate("document.documentElement.scrollWidth <= document.documentElement.clientWidth"))


CASES = {
    "draft": case_draft, "sidebar_nav": case_sidebar_nav, "popovers": case_popovers, "status_line": case_status_line,
    "details_open": case_details_open, "enter_key": case_enter_key, "one_selected": case_one_selected,
    "answered_fold": case_answered_fold, "topic_strip": case_topic_strip,
}

with sync_playwright() as p:
    b = p.chromium.launch(executable_path=chromium_path())
    for name, fn in CASES.items():
        if only and name not in only:
            continue
        try:
            fn(b)
        except Exception as e:  # a case that cannot run is a failure, not a skip
            check(f"{name} ran", False, f"{type(e).__name__}: {str(e)[:200]}")
    b.close()

sys.exit(0 if all(ok for _, ok in results) else 1)
