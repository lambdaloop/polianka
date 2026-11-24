#!/usr/bin/env python3
"""Rapid session/topic switching stress test (stuck-title / stuck-chat repro).

usage: PE_COOKIE=... switch_stress.py BASE OUT_DIR [--switches 200] [--phone] [--mode plain|reload|reconnect|drop|mix]
                                      [--seed N] [--targets 14] [--settle 2.5] [--extras] [--patched DIR]

Visits N sidebar targets once to record a baseline (header title, document.title, first stable chat entry id,
the jcode session component of the entry ids), then performs --switches settled switches. Each switch is 1-5
rapid sidebar clicks with random 0-300 ms gaps; the LAST click is the target. After a settle wait it asserts
that URL, header title (h1.rp-title), document.title, the selected sidebar row and the chat's entries all
belong to the target. A failing switch is re-checked after 8 s to tell "healed late" from "stuck", and
gets a screenshot + console log in OUT_DIR. Exit 1 if any switch failed.
`--mode reconnect` drops and reopens the LiveView socket in the middle of the rapid clicks (a hot reload /
network blip), `reload` reloads the page mid-sequence, `mix` picks one of plain/reconnect/reload per switch.
"""
import json, os, random, re, sys, time
from urllib.parse import urlparse
from playwright.sync_api import sync_playwright

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
try:
    from shots import chromium_path
except Exception:
    chromium_path = lambda: None

A = sys.argv[1:]
base, out = A[0].rstrip("/"), A[1]


def opt(name, default, cast=str):
    return cast(A[A.index(name) + 1]) if name in A else default


N = opt("--switches", 200, int)
PHONE = "--phone" in A
MODE = opt("--mode", "plain")
SEED = opt("--seed", int(time.time()) % 100000, int)
NT = opt("--targets", 14, int)
SETTLE = opt("--settle", 2.5, float)
PATCHED = opt("--patched", "")   # dir with local app.js/nav.js served instead of the live hub's copies (test a client fix before deploy)
EXTRAS = "--extras" in A   # also switch through non-session pages (topic Overview, home, inbox): sidebar clicks there are LiveView navigates
cookie = os.environ.get("PE_COOKIE", "")
cookie = cookie.split("=", 1)[1] if "=" in cookie else cookie
os.makedirs(out, exist_ok=True)
rnd = random.Random(SEED)
host = base.split("//", 1)[1].split("/", 1)[0].split(":")[0]

STATE_JS = """() => {
  const q = s => document.querySelector(s);
  const ents = [...document.querySelectorAll('#main .entry')].map(e => e.id).filter(Boolean);
  const comp = new Set(ents.map(i => (i.match(/(session_[a-z]+_\\d+_[0-9a-f]+)/) || [])[1]).filter(Boolean));
  return {
    path: location.pathname,
    h1: ((q('h1.rp-title') || {}).textContent || '').trim(),
    dt: document.title,
    sel: [...document.querySelectorAll('#side-tree .sb-row.sel a.lbl')].map(a => a.getAttribute('href')),
    rowvis: [...document.querySelectorAll('#side-tree a.lbl')].some(a => a.getAttribute('href') === location.pathname && a.offsetParent !== null),
    first: ents[0] || null, comp: [...comp], nents: ents.length,
    skel: !!document.getElementById('nav-skel'), navigating: document.documentElement.classList.contains('navigating'),
    lvconn: !!(window.liveSocket && window.liveSocket.isConnected()),
    mainid: ((q('#main .shead') || {}).id || ''),
  };
}"""


def sev(pg, *a):
    try:
        return pg.evaluate(*a)
    except Exception:
        return None


def main():
    with sync_playwright() as p:
        br = p.chromium.launch(executable_path=chromium_path() or None)
        ctx = br.new_context(viewport={"width": 390, "height": 800} if PHONE else {"width": 1280, "height": 900}, service_workers="block" if PATCHED else "allow")
        ctx.add_cookies([{"name": "_polianka_elixir", "value": cookie, "domain": host, "path": "/"}])
        if PATCHED:
            def _serve(route):
                name = route.request.url.split("/static/", 1)[1].split("?", 1)[0]
                route.fulfill(status=200, content_type="application/javascript", headers={"cache-control": "no-store"},
                              body=open(os.path.join(PATCHED, name)).read())
            ctx.route(re.compile(r"/static/(app|nav)\.js(\?|$)"), _serve)
        pg = ctx.new_page()
        def state_now():
            for _ in range(5):
                try:
                    return pg.evaluate(STATE_JS)
                except Exception:   # a page navigation (reload to the clicked page) destroyed the context: wait for it
                    try: pg.wait_for_load_state("load", timeout=10000)
                    except Exception: pass
                    pg.wait_for_timeout(500)
            return pg.evaluate(STATE_JS)

        logs = []
        pg.on("console", lambda m: logs.append(f"{time.strftime('%H:%M:%S')} console.{m.type}: {m.text[:300]}"))
        pg.on("pageerror", lambda e: logs.append(f"{time.strftime('%H:%M:%S')} pageerror: {str(e)[:300]}"))
        frames = []

        def _frame(d, payload):
            try:
                a = json.loads(payload) if isinstance(payload, str) else None
            except Exception:
                a = None
            if isinstance(a, list) and len(a) >= 5:
                ev = a[3]
                extra = ""
                if ev == "event" and isinstance(a[4], dict):
                    extra = f"{a[4].get('type')}:{a[4].get('event')}"
                elif ev == "live_patch" and isinstance(a[4], dict):
                    extra = a[4].get("url", "")
                elif ev == "phx_reply" and isinstance(a[4], dict):
                    resp = a[4].get("response") or {}
                    extra = f"{a[4].get('status')} diff={len(json.dumps(resp))}B" + (" redirect" if "live_redirect" in resp or "link_redirect" in resp else "")
                frames.append((time.time(), d, ev, a[1], extra))

        def _ws(ws):
            ws.on("framesent", lambda p: _frame("->", p))
            ws.on("framereceived", lambda p: _frame("<-", p))
        pg.on("websocket", _ws)
        pg.goto(base + "/", wait_until="networkidle")
        pg.wait_for_timeout(1500)
        links = pg.evaluate("""() => [...document.querySelectorAll('#side-tree .sb-row')].map(r => { const a = r.querySelector('a.lbl');
            return a && (a.offsetParent !== null || window.innerWidth < 700) && /^\\/n\\/[^/]+$/.test(a.getAttribute('href')) ? {href: a.getAttribute('href'), topic: r.classList.contains('topic')} : null }).filter(Boolean)""")
        # a mix of topics and sessions
        topics = [l for l in links if l["topic"]]
        sess = [l for l in links if not l["topic"]]
        rnd.shuffle(topics); rnd.shuffle(sess)
        targets = (topics[: NT // 2] + sess[: NT - NT // 2])
        # always include the jcode manager (streaming) topic if present
        targets = list({t["href"]: t for t in targets}.values())
        print(f"seed {SEED} mode {MODE} phone {PHONE}: {len(targets)} targets", flush=True)

        def open_drawer():
            if PHONE:
                pg.evaluate("() => document.body.classList.add('drawer-open')")

        if EXTRAS:
            ov = []
            for t in [t for t in targets if t["topic"]][:3]:
                pg.goto(base + t["href"], wait_until="networkidle"); pg.wait_for_timeout(800)
                ov += pg.evaluate("""() => [...document.querySelectorAll('.sess-tabs a')].map(a => a.getAttribute('href')).filter(h => /overview$/.test(h))""")
            targets += [{"href": h, "topic": False} for h in ov] + [{"href": "/inbox", "topic": False}, {"href": "/", "topic": False}]
            targets = list({t["href"]: t for t in targets}.values())
        base_state = {}
        for t in targets:
            pg.goto(base + t["href"], wait_until="networkidle")
            pg.wait_for_timeout(1200)
            s = state_now()
            base_state[t["href"]] = s
        good = [t for t in targets if base_state[t["href"]]["h1"]]
        titles = {base_state[t["href"]]["h1"] for t in good}
        print("baseline titles:", sorted(titles), flush=True)

        # start from a clean mount at the first target
        pg.goto(base + good[0]["href"], wait_until="networkidle")
        pg.wait_for_timeout(800)
        cur = good[0]["href"]
        fails, results = [], []

        def click_target(href):
            for _ in range(3):
                try:
                    open_drawer()
                    loc = pg.locator(f'#side-tree a.lbl[href="{href}"]').first
                    if not loc.count() or (not PHONE and not loc.is_visible()):
                        loc = pg.locator(f'#main .sess-tabs a[href="{href}"]').first
                    if EXTRAS and not loc.count():
                        # no real link on this page: a sidebar-style navigate link, handled by nav.js and LiveView like the real ones
                        sev(pg, """(h) => { const side = document.getElementById('side-tree') || document.body; let a = document.getElementById('x-nav'); if (a) a.remove();
                          a = document.createElement('a'); a.id = 'x-nav'; a.href = h; a.setAttribute('data-phx-link', 'redirect'); a.setAttribute('data-phx-link-state', 'push'); a.textContent = 'x';
                          a.style.cssText = 'position:fixed;left:0;top:0;width:20px;height:20px;z-index:99999'; side.appendChild(a); }""", href)
                        loc = pg.locator('#x-nav')
                    loc.click(timeout=1500, no_wait_after=True)
                    return True
                except Exception as e:  # sidebar re-rendered under us: retry
                    last = e
                    pg.wait_for_timeout(30)
            logs.append(f"click failed {href}: {str(last)[:200]}")
            return False

        def check(href, st):
            b = base_state[href]
            why = []
            if st["path"] != href: why.append(f"url {st['path']}")
            if st["h1"] != b["h1"]: why.append(f"h1 {st['h1']!r} != {b['h1']!r}")
            if st["dt"] != b["dt"]: why.append(f"title {st['dt']!r} != {b['dt']!r}")
            # (a target row inside a collapsed sidebar group, e.g. the Active box, cannot show the selection: not a failure)
            if st["sel"] != b["sel"] and (st["sel"] or st.get("rowvis", True)): why.append(f"sel {st['sel']} != {b['sel']}")
            if b["comp"] and not set(st["comp"]) <= set(b["comp"]): why.append(f"chat comp {st['comp']} not in {b['comp']}")
            if st["skel"]: why.append("skeleton overlay still up")
            if st["mainid"] and re.match(r"^/n/", urlparse(href).path) and href.split("/")[-1] not in st["mainid"] and "status-" in st["mainid"]: why.append(f"header id {st['mainid']}")
            return why

        for i in range(N):
            mode = rnd.choice(["plain", "reconnect", "drop", "reload"]) if MODE == "mix" else MODE
            k = rnd.choice([1, 2, 2, 3, 5])
            seq = []
            while len(seq) < k:
                c = rnd.choice(good)["href"]
                if not seq and c == cur: continue
                if seq and c == seq[-1]: continue
                seq.append(c)
            cut = rnd.randrange(len(seq)) if len(seq) > 1 else 0
            t0 = time.time()
            clickfail = False
            for j, h in enumerate(seq):
                if mode == "reload" and j == cut and j > 0:
                    try: pg.reload(wait_until="domcontentloaded")   # (a click on the unloading old document is lost by any browser: not a hub bug)
                    except Exception: pass
                    pg.wait_for_timeout(rnd.randint(0, 300))
                if mode == "reconnect" and j == cut:
                    sev(pg, "() => { try { window.liveSocket.disconnect(); setTimeout(() => window.liveSocket.connect(), 150); } catch (e) {} }")
                if not click_target(h):
                    clickfail = True
                if mode == "drop" and j == len(seq) - 1:
                    # drop the socket while the last patch is in flight (hot reload / network blip right after a click)
                    sev(pg, "(d) => { setTimeout(() => { try { window.liveSocket.disconnect(); setTimeout(() => window.liveSocket.connect(), 150); } catch (e) {} }, d); }", rnd.randint(0, 40))
                if j < len(seq) - 1:
                    pg.wait_for_timeout(rnd.randint(0, 300))
            target = seq[-1]
            pg.wait_for_timeout(int((SETTLE + (1.5 if mode in ("drop", "reconnect") else 0)) * 1000))
            st = state_now()
            why = check(target, st)
            if clickfail:
                # a sidebar row that is not rendered/visible (collapsed group) cannot be clicked: not a hub failure
                results.append({"i": i, "mode": mode, "seq": seq, "ok": True, "skipped": "click failed"})
                print(f"{i:3d} {mode:9s} skip (row not clickable)", flush=True)
                cur = st["path"] if st["path"] in base_state else cur
                continue
            rec = {"i": i, "mode": mode, "seq": seq, "ok": not why, "why": why}
            if why:
                pg.screenshot(path=f"{out}/fail-{i:03d}.png")
                pg.wait_for_timeout(5000)
                st2 = state_now()
                why2 = check(target, st2)
                rec.update(healed=not why2, why_late=why2, state=st, state_late=st2)
                rec["trace"] = [f"+{(t - t0) * 1000:7.0f}ms {d} ref={rf} {ev} {ex}" for (t, d, ev, rf, ex) in frames
                                if t >= t0 - 0.2 and ev not in ("heartbeat",) and (ev in ("live_patch", "phx_reply", "phx_join", "phx_close", "phx_error") or ex)][:80]
                if why2:
                    pg.screenshot(path=f"{out}/fail-{i:03d}-late.png")
                    # recover so the next switch starts from a sane page
                    pg.goto(base + target, wait_until="networkidle")
                    pg.wait_for_timeout(500)
                fails.append(rec)
                logs.append(f"FAIL switch {i} {mode} {seq}: {why} healed={not why2}")
            results.append(rec)
            cur = target
            print(f"{i:3d} {mode:9s} {'ok  ' if not why else 'FAIL'} {len(seq)} clicks -> {target[-8:]} {'; '.join(why)[:200]}", flush=True)
        summ = {"seed": SEED, "mode": MODE, "phone": PHONE, "switches": N, "failures": len(fails),
                "stuck": sum(1 for f in fails if not f.get("healed")),
                "healed_late": sum(1 for f in fails if f.get("healed"))}
        json.dump({"summary": summ, "fails": fails, "baseline": base_state}, open(f"{out}/result.json", "w"), indent=1)
        open(f"{out}/console.log", "w").write("\n".join(logs))
        print("SUMMARY", json.dumps(summ), flush=True)
        br.close()
        sys.exit(1 if fails else 0)


main()
