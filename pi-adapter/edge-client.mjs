// Edge client for the pi adapter: JSONL over the edge's local Unix socket (local.json).
// Reconnects with backoff and re-sends the hello; bounded send queue while disconnected
// (droppable frames first); request/response with timeouts (tool_req, decide).
import * as net from "node:net";

export const MAX_LINE = 4 * 1024 * 1024;
const DROPPABLE = new Set(["message_update", "tool_execution_update"]);

export class EdgeClient {
  /**
   * @param {object} o
   * @param {string} o.sock socket path
   * @param {() => object} o.hello builds the hello_child frame (called on every connect)
   * @param {(f: object) => void} o.onFrame frames other than replies and pong
   * @param {(welcome: object, n: number) => void} [o.onWelcome]
   * @param {(why: string) => void} [o.onRefused] edge sent `error` before the welcome (e.g. unknown_session)
   * @param {(m: string) => void} [o.log]
   * @param {number} [o.maxQueue]
   * @param {boolean} [o.reconnect]
   */
  constructor(o) {
    this.o = { maxQueue: 1000, reconnect: true, log: () => {}, onWelcome: () => {}, onRefused: () => {}, ...o };
    this.sock = null;
    this.ready = false;
    this.q = [];
    this.pending = new Map();
    this.n = 0;
    this.welcomes = 0;
    this.closed = false;
    this.backoff = 100;
    this.gap = 0;
  }

  connect() {
    if (this.closed) return;
    const s = net.createConnection(this.o.sock);
    this.sock = s;
    let buf = "";
    s.setEncoding("utf8");
    s.on("connect", () => {
      this.backoff = 100;
      s.write(JSON.stringify(this.o.hello()) + "\n");
    });
    s.on("data", (d) => {
      buf += d;
      let i;
      while ((i = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, i);
        buf = buf.slice(i + 1);
        if (line.trim()) this.#frame(line);
      }
      if (buf.length > MAX_LINE) { this.o.log("edge line too long, reconnecting"); s.destroy(); }
    });
    s.on("error", (e) => this.o.log(`edge socket: ${e.code ?? e.message}`));
    s.on("close", () => {
      const wasReady = this.ready;
      this.ready = false;
      this.sock = null;
      for (const [, p] of this.pending) p.fail(new Error("edge disconnected"));
      this.pending.clear();
      if (this.closed || !this.o.reconnect) return;
      const ms = wasReady ? 100 : this.backoff;
      this.backoff = Math.min(this.backoff * 2, 5000);
      setTimeout(() => this.connect(), ms).unref?.();
    });
  }

  #frame(line) {
    let f;
    try { f = JSON.parse(line); } catch { return this.o.log(`bad frame from edge: ${line.slice(0, 200)}`); }
    if (f.t === "welcome_child") {
      this.ready = true;
      this.welcomes++;
      this.o.onWelcome(f, this.welcomes);
      const q = this.q.filter((x) => x?.t !== "host_res"); this.q = [];
      for (const x of q) this.send(x);
      return;
    }
    if (f.t === "error" && !this.ready) { this.o.log(`edge refused: ${f.error}`); this.o.onRefused(f.error); return; }
    if (f.t === "pong") return;
    if ((f.t === "tool_res" || f.t === "decided") && this.pending.has(f.req_id)) {
      const p = this.pending.get(f.req_id); this.pending.delete(f.req_id); p.ok(f); return;
    }
    this.o.onFrame(f);
  }

  /** Send a frame now, or queue it (bounded) until the next welcome. */
  send(f) {
    if (this.ready && this.sock) return void this.sock.write(JSON.stringify(f) + "\n");
    // replies to pre-disconnect requests are useless: the edge already failed them
    if (f?.t === "host_res") return;
    if (this.q.length >= this.o.maxQueue) {
      const i = this.q.findIndex((x) => DROPPABLE.has(x?.ev?.type));
      if (i >= 0) this.q.splice(i, 1);
      else if (DROPPABLE.has(f?.ev?.type)) { this.gap++; return; }
      else {
        // never drop durable frames silently: drop the oldest, but mark the gap
        this.q.shift();
        this.gap++;
      }
    }
    if (this.gap > 0 && this.q.length < this.o.maxQueue) {
      this.q.push({ t: "host_event", ev: { type: "edge_gap", dropped: this.gap } });
      this.o.log(`edge queue full: dropped ${this.gap} frame(s)`);
      this.gap = 0;
      if (this.q.length >= this.o.maxQueue) this.q.shift();
    }
    this.q.push(f);
  }

  /** tool_req / decide: resolves with the reply frame, rejects on timeout or disconnect. */
  request(f, ms = 15000) {
    const req_id = f.req_id ?? `r${process.pid}_${++this.n}`;
    return new Promise((ok, fail) => {
      const t = setTimeout(() => { this.pending.delete(req_id); fail(new Error(`edge timeout (${f.t})`)); }, ms);
      this.pending.set(req_id, { ok: (x) => { clearTimeout(t); ok(x); }, fail: (e) => { clearTimeout(t); fail(e); } });
      if (!this.ready) { this.pending.delete(req_id); clearTimeout(t); return fail(new Error("edge not connected")); }
      this.send({ ...f, req_id });
    });
  }

  close() { this.closed = true; this.sock?.destroy(); }
}
