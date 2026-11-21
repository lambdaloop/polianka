#!/usr/bin/env node
// Polianka pi host: runs one pi AgentSession and connects it to the local edge
// (local.json over a Unix socket). The edge's Pi.Conn owns the topic; this
// process owns only the pi session. Restartable: with --session (or the
// session_file the edge returns in welcome_child) it reopens the transcript.
//
//   node host.mjs --session-id ID --sock PATH [--session FILE] [--backend pi|fake|MODULE]
//                 [--session-dir DIR] [--pi-pkg DIR]
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { EdgeClient } from "./edge-client.mjs";

function parseArgs(argv) {
  const a = {};
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i];
    if (!k.startsWith("--")) continue;
    const key = k.slice(2).replace(/-([a-z])/g, (_, c) => c.toUpperCase());
    const v = argv[i + 1];
    if (v === undefined || v.startsWith("--")) a[key] = true; else { a[key] = v; i++; }
  }
  return a;
}

const args = parseArgs(process.argv.slice(2));
const log = (m) => process.stderr.write(`[pi-host ${process.pid}] ${m}\n`);
if (!args.sessionId || !args.sock) { log("need --session-id and --sock"); process.exit(64); }

const here = path.dirname(new URL(import.meta.url).pathname);
const backendPath = { pi: "pi-backend.mjs", fake: "fake-pi.mjs" }[args.backend ?? process.env.POLIANKA_PI_BACKEND ?? "pi"];
const backend = await import(backendPath ? pathToFileURL(path.join(here, backendPath)).href : pathToFileURL(path.resolve(args.backend)).href);

const MAX_EV_BYTES = 256 * 1024;
let session = null;
let opening = null;
let exiting = false;

// Events go out slimmed: big message bodies are cut so one event stays well under the line cap.
function slim(ev) {
  let s = JSON.stringify(ev);
  if (s.length <= MAX_EV_BYTES) return ev;
  const { message, ...rest } = ev;
  return { ...rest, truncated: true, message: message ? { role: message.role, stopReason: message.stopReason } : undefined };
}

function state() {
  return {
    model: session?.model ? { provider: session.model.provider, id: session.model.id, name: session.model.name } : null,
    thinkingLevel: session?.thinkingLevel ?? null,
    isStreaming: !!session?.isStreaming,
    sessionFile: session?.sessionFile ?? null,
    sessionId: session?.sessionId ?? null,
  };
}

const edge = new EdgeClient({
  sock: args.sock,
  log,
  hello: () => ({ t: "hello_child", session_id: args.sessionId, pid: process.pid, cwd: process.cwd(), session_file: session?.sessionFile ?? args.session ?? null }),
  // only an unknown session is final; router_error/overloaded/etc. are transient and the client reconnects with backoff
  onRefused: (why) => {
    if (why === "unknown_session") { log(`refused by edge (${why}), exiting`); shutdown(2); }
    else log(`refused by edge (${why}), retrying`);
  },
  onWelcome: (w, n) => {
    log(`welcome #${n} topic=${w.topic} gen=${w.gen} resume=${w.resume}`);
    if (!session && !opening) opening = openSession(w).catch((e) => { log(`open failed: ${e?.stack ?? e}`); shutdown(3); });
    else if (session) edge.send({ t: "host_event", ev: { type: "host_ready", session_file: session.sessionFile, ...state() } });
  },
  onFrame: (f) => void onFrame(f),
});

async function openSession(w) {
  session = await backend.open({
    cwd: process.cwd(), session: args.session ?? w.session_file ?? undefined, sessionId: args.sessionId,
    sessionDir: args.sessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR, piPkg: args.piPkg,
  });
  session.subscribe((ev) => {
    edge.send({ t: "host_event", ev: slim(ev) });
  });
  const entries = session.sessionManager?.getEntries?.() ?? [];
  edge.send({ t: "host_event", ev: { type: "host_ready", session_file: session.sessionFile, entries: entries.length, ...state() } });
  log(`session ${session.sessionFile} (${entries.length} entries)`);
}

async function ready() {
  if (!session) await opening;
  if (!session) throw new Error("session not open");
  return session;
}

async function run(cmd) {
  const s = await ready();
  switch (cmd.type) {
    case "prompt":
      if (s.isStreaming) return { disposition: await s.followUp(cmd.message, cmd.images) };
      void s.prompt(cmd.message, { images: cmd.images, source: "rpc" }).catch((e) => log(`prompt failed: ${e?.message ?? e}`));
      return { disposition: "handled" };
    case "steer":
      if (s.isStreaming) return { disposition: await s.steer(cmd.message, cmd.images) };
      void s.prompt(cmd.message, { source: "rpc" }).catch(() => {});
      return { disposition: "handled" };
    case "follow_up":
      if (s.isStreaming) return { disposition: await s.followUp(cmd.message, cmd.images) };
      void s.prompt(cmd.message, { source: "rpc" }).catch(() => {});
      return { disposition: "handled" };
    case "abort":
      await s.abort();
      return { aborted: true };
    case "get_state":
      return state();
    case "get_entries": {
      const all = s.sessionManager?.getBranch?.() ?? s.sessionManager?.getEntries?.() ?? [];
      const n = Math.max(0, Math.min(Number(cmd.limit ?? 50), 500));
      return { total: all.length, entries: all.slice(-n) };
    }
    case "shutdown":
      setTimeout(() => shutdown(0), 10);
      return { shutting_down: true };
    default:
      throw new Error(`unknown command: ${cmd.type}`);
  }
}

// msg_id dedupe: the edge replays queued prompts until it sees host_res ok, so a replay
// of an already-run message answers with the first result instead of running it again.
const seen = new Map(); // msg_id -> Promise<result>
const SEEN_MAX = 1000;

async function runOnce(cmd) {
  const mid = cmd?.msg_id;
  if (!mid) return run(cmd);
  if (seen.has(mid)) { const r = await seen.get(mid); return { ...(r ?? {}), duplicate: true }; }
  const p = run(cmd);
  seen.set(mid, p);
  p.catch(() => seen.delete(mid));
  if (seen.size > SEEN_MAX) seen.delete(seen.keys().next().value);
  return p;
}

async function onFrame(f) {
  switch (f.t) {
    case "host_cmd":
      try {
        edge.send({ t: "host_res", req_id: f.req_id, ok: true, data: (await runOnce(f.cmd ?? {})) ?? null });
      } catch (e) {
        edge.send({ t: "host_res", req_id: f.req_id, ok: false, error: String(e?.message ?? e) });
      }
      return;
    case "deliver":
      try {
        const s = await ready();
        await s.sendCustomMessage(
          { customType: f.customType, content: f.content, display: f.display ?? true, details: { ...(f.details ?? {}), msg_id: f.msg_id } },
          { deliverAs: f.deliverAs ?? (s.isStreaming ? "steer" : "followUp"), triggerTurn: f.triggerTurn ?? true },
        );
        edge.send({ t: "delivered", msg_id: f.msg_id, at: new Date().toISOString() });
      } catch (e) { log(`deliver failed: ${e?.message ?? e}`); }
      return;
    case "ping":
      edge.send({ t: "pong" });
      return;
    case "error":
      log(`edge error: ${f.error}`);
      return;
    default:
      log(`ignoring frame ${f.t}`);
  }
}

async function shutdown(code) {
  if (exiting) return;
  exiting = true;
  try { if (session?.isStreaming) await session.abort(); } catch {}
  try { session?.dispose?.(); } catch {}
  edge.close();
  setTimeout(() => process.exit(code), 20);
}

process.on("SIGTERM", () => shutdown(0));
process.on("SIGINT", () => shutdown(0));
// launched by the edge (Polianka.Pi.Adapter): stdin is the port pipe, EOF means the owner is gone
if (args.exitOnStdinEof) {
  process.stdin.on("end", () => { log("stdin closed, owner gone"); shutdown(0); });
  process.stdin.on("error", () => shutdown(0));
  process.stdin.resume();
}
edge.connect();
