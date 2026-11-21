"""Browser checks against a running Elixir hub (autologin node): drafts survive a model
switch, a live socket reconnect and a page reload.
usage: scripts/web_checks.sh URL [NODE_ID]"""
import sys, os
sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from shots import chromium_path
from playwright.sync_api import sync_playwright

url = sys.argv[1].rstrip("/")
nid = sys.argv[2] if len(sys.argv) > 2 else "s_01M7ZQZAGA3C64HFN295PNE9GT"
text = "draft survives: model switch, reconnect, reload"
results = []


def check(name, ok, detail=""):
    results.append((name, ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))


with sync_playwright() as p:
    b = p.chromium.launch(executable_path=chromium_path())
    page = b.new_page()
    page.goto(f"{url}/n/{nid}")
    page.wait_for_selector("[data-phx-main].phx-connected", timeout=15000)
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
    page.wait_for_selector("[data-phx-main].phx-connected", timeout=15000)
    check("draft kept after socket reconnect", box.input_value() == text, box.input_value()[:40])

    # 3. reload: restored from localStorage
    page.reload()
    page.wait_for_selector("[data-phx-main].phx-connected", timeout=15000)
    page.wait_for_timeout(500)
    check("draft restored after reload", page.locator(f"#msg-{nid}").input_value() == text)
    page.evaluate(f"localStorage.removeItem('draft:{nid}')")
    b.close()

sys.exit(0 if all(ok for _, ok in results) else 1)
