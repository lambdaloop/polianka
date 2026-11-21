"""Parity screenshots: the TS hub (throwaway, on the hub.db copy) vs an Elixir node.
usage: scripts/parity_shots.sh ELIXIR_URL OUT_DIR [--ts]   (TS shots are taken once into OUT_DIR/../ts unless --ts)"""
import sys, os
sys.path.insert(0, os.environ.get("POLIANKA_REPO", "/groups/karashchuk/home/karashchukl/projects/pi/polianka") + "/scripts")
from pathlib import Path
from shots import Hub, Shooter, compare
url, out = sys.argv[1].rstrip("/"), Path(sys.argv[2])
views = ["/", "/t/t_01M7XDFDD2KVA2AVE6Y65G7JGF", "/n/s_01M7XDFDD3FF5A5NW29M42GZD0", "/n/s_01M7ZQZAGA3C64HFN295PNE9GT"]
names = ["home", "topic-jcode", "session-manager", "session-elixir"]
extra = os.environ.get("PARITY_VIEWS")
if extra:
    for v in extra.split(","):
        views.append(v); names.append(v.strip("/").replace("/", "-") or "home2")
ts = out.parent / "ts"
with Shooter(None, themes=["dark"], sizes=["desk", "phone"]) as sh:
    sh.capture([url + v for v in views], out / "elixir", names=names)
    print("elixir errors", sh.errors[:10], sh.warnings[:10])
if "--ts" in sys.argv or not ts.exists() or extra:
    with Hub(ref="HEAD", data="live", freeze=False) as hub, Shooter(hub, themes=["dark"], sizes=["desk", "phone"]) as sh:
        sh.capture(views, ts, names=names)
print(compare(ts, out / "elixir", out / "compare", "TS hub :8442", "Elixir")["index"])
