#!/usr/bin/env python3
"""Second harness client (stand-in for a jcode TUI attach): attaches to an
existing session on a daemon's API socket and records what it sees.
usage: attach_client.py API_SOCK SESSION_ID OUT_JSON SECONDS"""
import json, socket, sys, time
sock, sid, out, secs = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
s = socket.socket(socket.AF_UNIX); s.connect(sock); s.settimeout(0.5)
def snd(o): s.sendall((json.dumps(o) + "\n").encode())
snd({"v": 1, "id": 1, "req": "hello", "min_version": 1, "max_version": 1, "client": "spike-attach/0.1"})
snd({"v": 1, "id": 2, "req": "attach_session", "session_id": sid})
buf, evs, text = b"", [], {}
end = time.time() + secs
while time.time() < end:
    try:
        d = s.recv(65536)
    except socket.timeout:
        continue
    if not d:
        break
    buf += d
    *lines, buf = buf.split(b"\n")
    for l in lines:
        if not l.strip():
            continue
        e = json.loads(l)
        evs.append(e.get("ev"))
        if e.get("ev") == "text_delta":
            text[e.get("message_id") or ""] = text.get(e.get("message_id") or "", "") + e["text"]
json.dump({"events": evs, "text": text}, open(out, "w"))
