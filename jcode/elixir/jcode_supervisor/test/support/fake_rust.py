#!/usr/bin/python3
"""Fake jcode Rust for the jcode_supervisor tests.

fake_rust.py [--mode M] [--mode2 M] [--delay2 MS] [--code N] [--log FILE] [--sessions a,b] [--reload-bin PATH]
             [--caps a,b] (hello caps, e.g. records) [other args...]

Generation 1 runs --mode, later generations --mode2 (default normal) after
waiting --delay2 ms before they connect (default 0). It reads JCODE_SUPERVISOR_SOCK,
JCODE_GENERATION and JCODE_RELOAD_TOKEN, and appends one JSON line per event to --log. Modes:
  normal            hello, answer pings, exit 0 when the socket closes
  shutdown          hello, session.open/close, server.shutdown, exit --code (default 0)
  nopong            hello, never answer pings
  exit_after_hello  hello, exit --code
  reload            hello, reload.begin (binary --reload-bin, default this script), exit 0
  reload_cancel     hello, reload.begin, reload.cancel, exit --code
  badtoken          hello start=reload with a wrong token, then wait
  close             hello, close the socket, keep running
  reconnect         hello, close the socket, connect again, hello fresh, then normal
  intruder          hello, then a second process on the same socket sends hello fresh; the
                    first connection then serves until it is closed (logs eof if evicted)
  nohello           never connect
  exit              exit --code at once
  script            hello, then the steps of --script FILE (JSON {"1": [...], "2": [...], "*": [...]} by generation):
                    ["call", type, body]  ["send", type, body] (no wait)  ["wait_deliver", n]  ["deliver_result", R]
                    ["serve"]  ["exit", code]  ["reload"] (reload.begin, exit 0)  ["close"]
                    ["wait_file", path] (answer pings until path exists)
                    ["wait_deliver_total", n] waits until n deliver requests in all have come (they can come while a
                    call waits for its response). ["pause", ms] answers frames for ms milliseconds.
                    Deliver requests get {"result": R} (default "accepted"); R "none" leaves them unanswered and
                    R "error" answers with an error frame. Each one is logged as "deliver".
                    ["stop_result", R]: session.stop requests get {"stopped": R == "stopped"} (default "stopped",
                    also "gone"); "none" and "error" as for deliver. Each one is logged as "session_stop".
                    ["wait_stop", n] waits until n session.stop requests in all have come.
Unknown arguments are logged (argv) and ignored. Stdin EOF (the supervisor went away) ends the process.
"""
import json
import os
import select
import socket
import sys
import threading
import time

args = sys.argv[1:]
opts = {"--script": None, "--mode": "normal", "--mode2": "normal", "--code": "0", "--log": None, "--sessions": "", "--reload-bin": None, "--delay2": "0", "--caps": ""}
i = 0
while i < len(args):
    if args[i] in opts and i + 1 < len(args):
        opts[args[i]] = args[i + 1]
        i += 2
    else:
        i += 1

gen = int(os.environ.get("JCODE_GENERATION", "0"))
token = os.environ.get("JCODE_RELOAD_TOKEN")
sock_path = os.environ.get("JCODE_SUPERVISOR_SOCK")
mode = opts["--mode"] if gen <= 1 else opts["--mode2"]
code = int(opts["--code"])
lock = threading.Lock()
deliver_result = ["accepted"]
stop_result = ["stopped"]


def log(event, **kw):
    if not opts["--log"]:
        return
    kw.update(gen=gen, event=event)
    with lock, open(opts["--log"], "a") as f:
        f.write(json.dumps(kw) + "\n")


def watch_stdin():
    try:
        while sys.stdin.buffer.read(4096):
            pass
    except Exception:
        pass
    log("stdin_eof")
    os._exit(0)


threading.Thread(target=watch_stdin, daemon=True).start()
env = {k: v for k, v in os.environ.items() if k.startswith(("JCODE_", "RELEASE_", "POLIANKA_")) or k in ("ROOTDIR", "BINDIR", "EMU")}
log("start", argv=sys.argv[1:], env=env, mode=mode, pid=os.getpid())


class Conn:
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(sock_path)
        self.f = self.s.makefile("rb")
        self.n = 0
        self.delivers = 0
        self.stops = 0

    def send(self, frame):
        self.s.sendall((json.dumps(frame) + "\n").encode())

    def req(self, type_, body):
        self.n += 1
        rid = "r-%d" % self.n
        self.send({"v": 1, "kind": "req", "id": rid, "type": type_, "body": body})
        return rid

    def read(self):
        line = self.f.readline()
        return json.loads(line) if line else None

    def call(self, type_, body, pong=True):
        """Sends a request and returns its response, answering pings meanwhile."""
        rid = self.req(type_, body)
        while True:
            frame = self.read()
            if frame is None:
                return None
            if frame.get("kind") == "res" and frame.get("id") == rid:
                log("res", type=type_, frame=frame)
                return frame
            self.handle(frame, pong)

    def handle(self, frame, pong=True):
        if frame.get("kind") == "req" and frame.get("type") == "ping":
            log("ping", id=frame["id"])
            if pong:
                self.send({"v": 1, "kind": "res", "id": frame["id"], "ok": True, "body": {}})
        elif frame.get("kind") == "req" and frame.get("type") == "session.stop":
            self.stops += 1
            log("session_stop", frame=frame, result=stop_result[0])
            if stop_result[0] == "error":
                err = {"code": "internal", "message": "cannot stop"}
                self.send({"v": 1, "kind": "res", "id": frame["id"], "ok": False, "error": err})
            elif stop_result[0] != "none":
                body = {"stopped": stop_result[0] == "stopped"}
                self.send({"v": 1, "kind": "res", "id": frame["id"], "ok": True, "body": body})
        elif frame.get("kind") == "req" and frame.get("type") == "deliver":
            self.delivers += 1
            log("deliver", frame=frame, result=deliver_result[0])
            if deliver_result[0] == "error":
                err = {"code": "busy", "message": "try later"}
                self.send({"v": 1, "kind": "res", "id": frame["id"], "ok": False, "error": err})
            elif deliver_result[0] != "none":
                self.send({"v": 1, "kind": "res", "id": frame["id"], "ok": True, "body": {"result": deliver_result[0]}})

    def wait_deliver(self, n):
        self.wait_count("delivers", n)

    def wait_stop(self, n):
        # Absolute: stops can arrive while a session.close call still waits for its response.
        self.wait_count("stops", n - self.stops)

    def wait_count(self, attr, n):
        target = getattr(self, attr) + n
        while getattr(self, attr) < target:
            frame = self.read()
            if frame is None:
                log("eof")
                return
            self.handle(frame)

    def serve(self, pong=True):
        while True:
            frame = self.read()
            if frame is None:
                log("eof")
                return
            self.handle(frame, pong)

    def pause(self, ms):
        end = time.monotonic() + ms / 1000.0
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return
            ready, _, _ = select.select([self.s], [], [], left)
            if ready:
                frame = self.read()
                if frame is None:
                    log("eof")
                    return
                self.handle(frame)

    def wait_file(self, path):
        while not os.path.exists(path):
            ready, _, _ = select.select([self.s], [], [], 0.02)
            if ready:
                frame = self.read()
                if frame is None:
                    log("eof")
                    return
                self.handle(frame)

    def close(self):
        self.f.close()
        self.s.close()


def hello(conn, start=None, tok=None):
    body = {
        "role": "rust",
        "pid": os.getpid(),
        "build_id": "fake 0.0.0",
        "generation": gen,
        "start": start or ("reload" if token else "fresh"),
        "sessions": [s for s in opts["--sessions"].split(",") if s],
        "caps": [c for c in opts["--caps"].split(",") if c],
    }
    tok = tok if tok is not None else token
    if tok:
        body["reload_token"] = tok
    return conn.call("hello", body)


def forever():
    while True:
        time.sleep(3600)


def main():
    if mode == "exit":
        os._exit(code)
    if mode == "nohello":
        forever()
    if gen > 1:
        time.sleep(int(opts["--delay2"]) / 1000.0)
    conn = Conn()
    if mode == "badtoken":
        hello(conn, start="reload", tok="rl-wrong")
        conn.serve()
        forever()
    res = hello(conn)
    if mode == "normal":
        conn.serve()
        os._exit(0)
    if mode == "nopong":
        conn.serve(pong=False)
        forever()
    if mode == "exit_after_hello":
        os._exit(code)
    if mode == "intruder":
        threading.Thread(target=hello, args=(Conn(),), kwargs={"start": "fresh"}, daemon=True).start()
        conn.serve()
        os._exit(0)
    if mode == "shutdown":
        conn.call("session.open", {"session_id": "ses_a", "cwd": "/tmp"})
        conn.call("session.open", {"session_id": "ses_b", "cwd": "/tmp", "parent_session_id": "ses_a"})
        conn.call("session.close", {"session_id": "ses_b", "reason": "closed"})
        conn.call("server.shutdown", {"reason": "user_quit"})
        os._exit(code)
    if mode in ("reload", "reload_cancel"):
        binary = opts["--reload-bin"] or os.path.realpath(__file__)
        r = conn.call("reload.begin", {"binary": binary, "build_id": "fake 0.0.1", "reason": "test"})
        if mode == "reload_cancel":
            conn.call("reload.cancel", {"reload_token": r["body"]["reload_token"]})
            os._exit(code)
        os._exit(0)
    if mode == "close":
        conn.close()
        log("closed")
        forever()
    if mode == "reconnect":
        conn.close()
        time.sleep(0.2)
        conn = Conn()
        hello(conn, start="fresh")
        conn.serve()
        os._exit(0)
    if mode == "script":
        with open(opts["--script"]) as f:
            script = json.load(f)
        for step in script.get(str(gen), script.get("*", [])):
            op = step[0]
            log("step", step=step)
            if op == "call":
                conn.call(step[1], step[2])
            elif op == "send":
                conn.req(step[1], step[2])
            elif op == "wait_deliver":
                conn.wait_deliver(step[1])
            elif op == "deliver_result":
                deliver_result[0] = step[1]
            elif op == "wait_deliver_total":
                conn.wait_count("delivers", step[1] - conn.delivers)
            elif op == "pause":
                conn.pause(step[1])
            elif op == "wait_stop":
                conn.wait_stop(step[1])
            elif op == "stop_result":
                stop_result[0] = step[1]
            elif op == "serve":
                conn.serve()
            elif op == "exit":
                os._exit(step[1])
            elif op == "reload":
                binary = opts["--reload-bin"] or os.path.realpath(__file__)
                conn.call("reload.begin", {"binary": binary, "build_id": "fake 0.0.1", "reason": "test"})
                os._exit(0)
            elif op == "close":
                conn.close()
            elif op == "wait_file":
                conn.wait_file(step[1])
        log("script_done")
        conn.serve()
        os._exit(0)
    log("unknown_mode", mode=mode)
    os._exit(9)


if __name__ == "__main__":
    _ = res = None
    main()
