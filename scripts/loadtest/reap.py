#!/usr/bin/env python3
"""Kill every process whose JCODE_RUNTIME_DIR or JCODE_HOME points inside a load-test run dir.

Daemons are detached with setsid on purpose (sessions outlive a hub restart), so killing the
instance's process group does not reach them. Usage: reap.py <run-dir> [grace_seconds]
"""
import os
import signal
import sys
import time

run = os.path.realpath(sys.argv[1]).rstrip('/')
grace = float(sys.argv[2]) if len(sys.argv) > 2 else 5.0
me = os.getpid()


def under_run(v):
    return v == run or v.startswith(run + '/')


def mine(pid):
    try:
        with open(f'/proc/{pid}/environ', 'rb') as f:
            env = f.read().split(b'\0')
    except OSError:
        return False
    for kv in env:
        for key in (b'JCODE_RUNTIME_DIR=', b'JCODE_HOME='):
            if kv.startswith(key) and under_run(kv[len(key):].decode(errors='replace')):
                return True
    return False


def live_pids():
    out = []
    for name in os.listdir('/proc'):
        if name.isdigit() and int(name) != me and mine(int(name)):
            out.append(int(name))
    return out


def alive(pid):
    try:
        with open(f'/proc/{pid}/stat') as f:
            return f.read().rsplit(')', 1)[1].split()[0] != 'Z'
    except OSError:
        return False


pids = live_pids()
for pid in pids:
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass
deadline = time.time() + grace
while time.time() < deadline and any(alive(p) for p in pids):
    time.sleep(0.2)
left = [p for p in pids if alive(p)]
for pid in left:
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
print(f'reap {run}: termed {len(pids)}, killed {len(left)}')
