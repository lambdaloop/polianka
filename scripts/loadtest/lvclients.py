#!/usr/bin/env python3
# Load-test LiveView clients (test instance only): N websocket clients join LiveView pages the way the
# browser does (GET page, Phoenix vsn 2.0.0 join over /live/websocket) and hold them open. Records the
# join reply time per client and the first time each token (tokens like lvt<tag>m<i>x<n>) appears in a pushed frame.
# usage: lvclients.py RUN PORT PATHS_JSON N HOLD_S OUT_JSON
import json, re, sys, threading, time, urllib.request
import websocket  # websocket-client
run, port, paths_file, n, hold, out = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4]), float(sys.argv[5]), sys.argv[6]
paths = json.load(open(paths_file))
cookie = open(run + "/cookie.txt").read().strip()
base = f"http://127.0.0.1:{port}"
TOK = re.compile(r"lvt\w+?m\d+x\d+")
lock = threading.Lock()
res = {"join_ms": [], "errors": [], "frames": 0, "bytes": 0, "tok_first": {}, "page_ms": [], "clients": n}
t_start = time.time()

def get_page(path):
    t0 = time.perf_counter()
    req = urllib.request.Request(base + path, headers={"Cookie": "_polianka_elixir=" + cookie})
    with urllib.request.urlopen(req, timeout=60) as r:
        html = r.read().decode("utf-8", "replace")
    return html, (time.perf_counter() - t0) * 1000

def parse(html):
    csrf = re.search(r'<meta name="csrf-token" content="([^"]+)"', html)
    tag = re.search(r"<[^>]*data-phx-main[^>]*>", html)
    if not (csrf and tag):
        return None
    t = tag.group(0)
    lid = re.search(r'id="([^"]+)"', t)
    sess = re.search(r'data-phx-session="([^"]*)"', t)
    stat = re.search(r'data-phx-static="([^"]*)"', t)
    return csrf.group(1), lid.group(1), sess.group(1), stat.group(1)

def client(i, path):
    try:
        html, page_ms = get_page(path)
        with lock:
            res["page_ms"].append(page_ms)
        info = parse(html)
        if not info:
            raise RuntimeError("no LiveView mount in " + path)
        csrf, lid, sess, stat = info
        url = f"ws://127.0.0.1:{port}/live/websocket?_csrf_token={csrf}&vsn=2.0.0"
        ws = websocket.create_connection(url, timeout=5, header=["Cookie: _polianka_elixir=" + cookie], origin=base)
        topic = "lv:" + lid
        join = ["1", str(i + 1), topic, "phx_join",
                {"url": base + path, "params": {"_csrf_token": csrf, "_mounts": 0}, "session": sess, "static": stat}]
        t0 = time.perf_counter()
        ws.send(json.dumps(join))
        joined = False
        end = time.time() + hold
        last_hb = time.time()
        while time.time() < end:
            if time.time() - last_hb > 25:
                ws.send(json.dumps([None, "hb" + str(i), "phoenix", "heartbeat", {}])); last_hb = time.time()
            try:
                raw = ws.recv()
            except websocket.WebSocketTimeoutException:
                continue
            now = time.time()
            if not joined:
                try:
                    msg = json.loads(raw)
                    if msg[3] == "phx_reply" and msg[4].get("status") == "ok":
                        joined = True
                        with lock:
                            res["join_ms"].append((time.perf_counter() - t0) * 1000)
                except Exception:
                    pass
                continue
            with lock:
                res["frames"] += 1
                res["bytes"] += len(raw)
                for tok in set(TOK.findall(raw)):
                    res["tok_first"].setdefault(tok, now)
        ws.close()
    except Exception as e:  # keep the error text short
        with lock:
            res["errors"].append(f"{i} {path}: {type(e).__name__}: {str(e)[:120]}")

threads = []
for i in range(n):
    th = threading.Thread(target=client, args=(i, paths[i % len(paths)]), daemon=True)
    th.start(); threads.append(th)
for th in threads:
    th.join(hold + 120)
res["t_start"] = t_start
res["t_end"] = time.time()
json.dump(res, open(out, "w"))
print("clients", n, "joined", len(res["join_ms"]), "errors", len(res["errors"]), "frames", res["frames"], "tokens", len(res["tok_first"]))
