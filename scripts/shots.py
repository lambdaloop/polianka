"""Local browser helper for the Playwright check scripts (replaces the TS repo's scripts/shots.py).

Run the scripts with this repo's pixi web env: `pixi run -e web python scripts/<x>.py ...`
(first time: `pixi run -e web playwright-install`).
"""
import glob
import os


def chromium_path() -> str:
    env = os.environ.get("POLIANKA_CHROMIUM")
    if env:
        return env
    base = os.path.expanduser("~/.cache/ms-playwright")
    c = (sorted(glob.glob(base + "/chromium_headless_shell-*/*/chrome-headless-shell"))
         or sorted(glob.glob(base + "/chromium-*/chrome-linux*/chrome")))
    if not c:
        raise SystemExit("shots: no Chromium under ~/.cache/ms-playwright (run `pixi run -e web playwright-install` or set POLIANKA_CHROMIUM)")
    return c[-1]
