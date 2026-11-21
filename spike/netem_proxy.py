#!/usr/bin/env python3
"""Userspace stand-in for tc netem (no root here): a TCP proxy adding one-way
delay (RTT = 2*DELAY_MS), a 2% chance per chunk of a retransmit-sized stall,
and a partition while the file PARTITION_FILE exists (data is held, not
forwarded, and new connections are accepted but blackholed).
usage: netem_proxy.py LISTEN_PORT UPSTREAM_PORT DELAY_MS LOSS PARTITION_FILE"""
import asyncio, os, random, sys, time
lport, uport, delay, loss, pfile = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]) / 1000, float(sys.argv[4]), sys.argv[5]
RTO = 0.3

async def pump(r, w):
    q = asyncio.Queue()
    async def reader():
        while True:
            d = await r.read(65536)
            if not d:
                await q.put(None); return
            extra = RTO if random.random() < loss else 0
            await q.put((time.monotonic() + delay + extra, d))
    async def writer():
        last = 0
        while True:
            item = await q.get()
            if item is None:
                break
            due, d = item
            due = max(due, last)
            last = due
            while os.path.exists(pfile):
                await asyncio.sleep(0.05)
            await asyncio.sleep(max(0, due - time.monotonic()))
            try:
                w.write(d); await w.drain()
            except Exception:
                break
        try: w.close()
        except Exception: pass
    await asyncio.gather(reader(), writer(), return_exceptions=True)

async def handle(cr, cw):
    while os.path.exists(pfile):
        await asyncio.sleep(0.05)
    try:
        ur, uw = await asyncio.open_connection("127.0.0.1", uport)
    except Exception:
        cw.close(); return
    await asyncio.gather(pump(cr, uw), pump(ur, cw), return_exceptions=True)

async def main():
    srv = await asyncio.start_server(handle, "127.0.0.1", lport)
    async with srv:
        await srv.serve_forever()
asyncio.run(main())
