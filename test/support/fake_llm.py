#!/usr/bin/env python3
"""Scripted OpenAI-compatible chat/completions server for tests and the spike.

The last user message drives the turn (directives, one per message):
  loop N [edit]   N tool calls one at a time (bash `echo i`, or a write to
                  spike-edit-<i>.txt with `edit`), then a final text
  bg SECS         one background bash `sleep SECS; echo bg-done`, then text
  text N [MS]     stream N words, MS ms apart (default 20)
  sleep SECS      wait SECS, then text
  steps K N [MS]  K steps of N streamed words then a bash call (`echo i`) in the same message, then N words
  cmds            one bash call per command of $FAKE_LLM_CMDS (JSON list), then text
  fail CODE [N]   HTTP CODE for the first N requests of this prompt (default 1), then text
                  "recovered"; N=99 keeps the provider failing (retry/backoff)
  ipy SECS        one ipython cell `time.sleep(SECS)` (a blocking cell), then text
anything else     reply "ok"
Every request is appended as one JSON line to $FAKE_LLM_LOG (if set).
"""
import json, os, re, sys, time, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = os.environ.get("FAKE_LLM_LOG")
_lock = threading.Lock()
FAILS = {}


def log(rec):
    if LOG:
        with _lock, open(LOG, "a") as f:
            f.write(json.dumps(rec) + "\n")


def text_of(msg):
    c = msg.get("content")
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    return ""


def plan(messages):
    """Return ("tool", name, args) or ("text", words, delay_ms)."""
    last_user = max((i for i, m in enumerate(messages) if m.get("role") == "user"), default=-1)
    directive = ""
    for m in reversed(messages[: last_user + 1]):
        if m.get("role") == "user":
            # Only a short message whose first line is a directive counts:
            # jcode's side requests (summaries, memory) embed whole
            # transcripts and must get a quick plain answer.
            t = text_of(m).strip()
            line = re.sub(r"^\s*\[[^\]]*\]\s*", "", t.splitlines()[0] if t else "")
            w = line.strip().split()
            if len(t) < 200 and w and w[0] in ("loop", "bg", "text", "sleep", "cmds", "steps", "fail", "ipy"):
                directive = line.strip()
            break
    done = sum(1 for m in messages[last_user + 1 :] if m.get("role") == "tool")
    w = directive.split()
    if not w:
        return ("text", ["ok"], 0)
    if w[0] == "loop":
        n = int(w[1]); edit = len(w) > 2 and w[2] == "edit"
        if done < n:
            if edit:
                return ("tool", "write", {"file_path": f"spike-edit-{done}.txt", "content": f"edit {done}\n"})
            return ("tool", "bash", {"command": f"echo {done}"})
        return ("text", [f"loop done {n}"], 0)
    if w[0] == "bg":
        if done == 0:
            return ("tool", "bash", {"command": f"sleep {w[1]}; echo bg-done", "run_in_background": True, "wake": True})
        return ("text", ["bg started"], 0)
    if w[0] == "cmds":
        cmds = json.loads(os.environ.get("FAKE_LLM_CMDS", "[]"))
        if done < len(cmds):
            return ("tool", "bash", {"command": cmds[done]})
        return ("text", [f"cmds done {len(cmds)}"], 0)
    if w[0] == "text":
        n = int(w[1]); ms = int(w[2]) if len(w) > 2 else 20
        return ("text", [f"w{i}" for i in range(n)], ms)
    if w[0] == "steps":
        k, n = int(w[1]), int(w[2]); ms = int(w[3]) if len(w) > 3 else 20
        if done < k:
            return ("tool", "bash", {"command": f"echo {done}"}, [f"s{done}w{i}" for i in range(n)], ms)
        return ("text", [f"s{k}w{i}" for i in range(n)], ms)
    if w[0] == "sleep":
        time.sleep(float(w[1]))
        return ("text", ["slept"], 0)
    if w[0] == "ipy":
        if done == 0:
            return ("tool", "ipython", {"code": f"import time\ntime.sleep({float(w[1])})", "timeout_seconds": 120})
        return ("text", ["ipy done"], 0)
    if w[0] == "fail":
        return ("fail", int(w[1]), int(w[2]) if len(w) > 2 else 1)
    return ("text", ["ok"], 0)


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            return self._json(200, {"object": "list", "data": [{"id": "fake", "object": "model", "context_length": 200000}]})
        self._json(404, {"error": "not found"})

    def do_POST(self):
        n = int(self.headers.get("content-length", 0))
        body = json.loads(self.rfile.read(n) or b"{}")
        msgs = body.get("messages", [])
        p = plan(msgs)
        users = [text_of(m) for m in msgs if m.get("role") == "user"]
        log({"t": time.time(), "path": self.path, "n": len(msgs), "plan": p[:2], "stream": body.get("stream", False),
             "roles": [m.get("role") for m in msgs], "last_user": (users[-1] if users else "")[-300:],
             "last_tool": next((text_of(m)[-2000:] for m in reversed(msgs) if m.get("role") == "tool"), None)})
        if p[0] == "fail":
            key = users[-1] if users else ""
            with _lock:
                seen = FAILS.get(key, 0)
                FAILS[key] = seen + 1
            if seen < p[2]:
                return self._json(p[1], {"error": {"message": "fake transient failure", "type": "server_error"}})
            p = ("text", ["recovered"], 0)
        cid = f"chatcmpl-{int(time.time()*1000)}"
        if not body.get("stream"):
            if p[0] == "tool":
                msg = {"role": "assistant", "content": None, "tool_calls": [{"id": f"call_{cid}", "type": "function", "function": {"name": p[1], "arguments": json.dumps(p[2])}}]}
                fr = "tool_calls"
            else:
                msg = {"role": "assistant", "content": " ".join(p[1])}
                fr = "stop"
            return self._json(200, {"id": cid, "object": "chat.completion", "model": "fake", "choices": [{"index": 0, "message": msg, "finish_reason": fr}], "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}})
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "close")
        self.end_headers()

        def ev(delta, fr=None, usage=None):
            ch = {"id": cid, "object": "chat.completion.chunk", "model": "fake", "choices": [{"index": 0, "delta": delta, "finish_reason": fr}]}
            if usage:
                ch["usage"] = usage
            self.wfile.write(f"data: {json.dumps(ch)}\n\n".encode())
            self.wfile.flush()

        try:
            if p[0] == "tool":
                if len(p) > 3:  # text streamed before the call, in the same message
                    ev({"role": "assistant", "content": ""})
                    for i, word in enumerate(p[3]):
                        ev({"content": (" " if i else "") + word})
                        time.sleep(p[4] / 1000)
                ev({"role": "assistant", "tool_calls": [{"index": 0, "id": f"call_{cid}", "type": "function", "function": {"name": p[1], "arguments": ""}}]})
                ev({"tool_calls": [{"index": 0, "function": {"arguments": json.dumps(p[2])}}]})
                ev({}, "tool_calls", {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15})
            else:
                ev({"role": "assistant", "content": ""})
                for i, word in enumerate(p[1]):
                    ev({"content": (" " if i else "") + word})
                    if p[2]:
                        time.sleep(p[2] / 1000)
                ev({}, "stop", {"prompt_tokens": 10, "completion_tokens": len(p[1]), "total_tokens": 10 + len(p[1])})
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    srv = ThreadingHTTPServer(("127.0.0.1", port), H)
    srv.daemon_threads = True
    print(srv.server_address[1], flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
