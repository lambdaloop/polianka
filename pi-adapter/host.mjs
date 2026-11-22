#!/usr/bin/env node
// Polianka pi host: runs one pi AgentSession and connects it to the local edge
// (local.json over a Unix socket). The edge's Pi.Conn owns the topic; this
// process owns only the pi session. Restartable: with --session (or the
// session_file the edge returns in welcome_child) it reopens the transcript.
//
//   node host.mjs --session-id ID --sock PATH [--session FILE] [--backend pi|fake|MODULE]
//                 [--session-dir DIR] [--pi-pkg DIR]
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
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

// ---- welcome_child tools as pi custom tools: each call is a tool_req round trip to the edge.
// The edge answers within its budget (a handle for long work), so the timeout here is a backstop.
const TOOL_TIMEOUT_MS = Number(process.env.POLIANKA_TOOL_TIMEOUT_MS ?? 5000);

function edgeTools(specs) {
  return (Array.isArray(specs) ? specs : []).filter((s) => s?.name).map((s) => ({
    name: s.name,
    label: s.name,
    description: s.description ?? s.name,
    parameters: s.parameters ?? { type: "object", properties: {} },
    async execute(_id, params) {
      let r;
      try {
        r = await edge.request({ t: "tool_req", tool: s.name, args: params ?? {}, session_id: args.sessionId }, TOOL_TIMEOUT_MS);
      } catch (e) {
        throw new Error(`${s.name}: polianka edge unavailable (${e?.message ?? e})`);
      }
      if (!r.ok || r.is_error) throw new Error(r.text ?? `${s.name} failed`);
      return { content: [{ type: "text", text: r.text ?? "" }], details: r.details ?? {} };
    },
  }));
}

// ---- extension UI over the edge (rpc-mode semantics): dialogs become ui_request frames and
// resolve on ui_answer; every dialog has a timeout so an absent UI can't hang pi.
const UI_TIMEOUT_MS = Number(process.env.POLIANKA_UI_TIMEOUT_MS ?? 300000);
const uiPending = new Map();

function dialog(opts, dflt, req, parse) {
  if (opts?.signal?.aborted) return Promise.resolve(dflt);
  const id = randomUUID();
  return new Promise((resolve) => {
    const done = (v) => { clearTimeout(t); opts?.signal?.removeEventListener?.("abort", onAbort); uiPending.delete(id); resolve(v); };
    const onAbort = () => done(dflt);
    const t = setTimeout(() => done(dflt), opts?.timeout ?? UI_TIMEOUT_MS);
    opts?.signal?.addEventListener?.("abort", onAbort, { once: true });
    uiPending.set(id, (r) => done(parse(r ?? {})));
    edge.send({ t: "ui_request", id, ...req, timeout: opts?.timeout ?? UI_TIMEOUT_MS });
  });
}
const fire = (req) => edge.send({ t: "ui_request", id: randomUUID(), ...req });
const val = (r) => (r.cancelled ? undefined : r.value);

const uiContext = {
  select: (title, options, o) => dialog(o, undefined, { method: "select", title, options }, val),
  confirm: (title, message, o) => dialog(o, false, { method: "confirm", title, message }, (r) => (r.cancelled ? false : !!r.confirmed)),
  input: (title, placeholder, o) => dialog(o, undefined, { method: "input", title, placeholder }, val),
  editor: (title, prefill) => dialog(undefined, undefined, { method: "editor", title, prefill }, val),
  notify: (message, type) => fire({ method: "notify", message, notifyType: type }),
  setStatus: (key, text) => fire({ method: "setStatus", statusKey: key, statusText: text }),
  setWidget: (key, content, o) => { if (content === undefined || Array.isArray(content)) fire({ method: "setWidget", widgetKey: key, widgetLines: content, widgetPlacement: o?.placement }); },
  setTitle: (title) => fire({ method: "setTitle", title }),
  setEditorText: (text) => fire({ method: "set_editor_text", text }),
  pasteToEditor(text) { this.setEditorText(text); },
  getEditorText: () => "",
  onTerminalInput: () => () => {},
  setWorkingMessage() {}, setWorkingVisible() {}, setWorkingIndicator() {}, setHiddenThinkingLabel() {},
  setFooter() {}, setHeader() {}, addAutocompleteProvider() {}, setEditorComponent() {},
  getEditorComponent: () => undefined,
  custom: async () => undefined,
  get theme() { return undefined; },
  getAllThemes: () => [], getTheme: () => undefined,
  setTheme: () => ({ success: false, error: "no theme in headless pi" }),
  getToolsExpanded: () => false, setToolsExpanded() {},
};

async function openSession(w) {
  session = await backend.open({
    cwd: process.cwd(), session: args.session ?? w.session_file ?? undefined, sessionId: args.sessionId,
    sessionDir: args.sessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR, piPkg: args.piPkg,
    customTools: edgeTools(w.tools), uiContext,
  });
  loadSeen();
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
// Persisted next to the session file (written before the command runs), so a replay
// after a host or node restart is not run twice either (at most once).
const seen = new Map(); // msg_id -> Promise<result>
const SEEN_MAX = 1000;
let seenFile = null;
let seenDone = {}; // msg_id -> result | null (started, outcome unknown)

function loadSeen() {
  if (!session?.sessionFile) return;
  seenFile = `${session.sessionFile}.polianka-msgids.json`;
  try { seenDone = JSON.parse(fs.readFileSync(seenFile, "utf8")) ?? {}; } catch { seenDone = {}; }
  for (const [mid, r] of Object.entries(seenDone)) seen.set(mid, Promise.resolve(r ?? { disposition: "handled", recovered: true }));
}

function saveSeen() {
  if (!seenFile) return;
  const keys = Object.keys(seenDone);
  for (const k of keys.slice(0, Math.max(0, keys.length - SEEN_MAX))) delete seenDone[k];
  const tmp = `${seenFile}.${process.pid}.${Math.random().toString(36).slice(2)}.tmp`;
  try {
    const fd = fs.openSync(tmp, "w");
    try { fs.writeSync(fd, JSON.stringify(seenDone)); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
    fs.renameSync(tmp, seenFile);
    try { const d = fs.openSync(path.dirname(seenFile), "r"); try { fs.fsyncSync(d); } finally { fs.closeSync(d); } } catch {}
  } catch (e) { log(`saving ${seenFile} failed: ${e?.message ?? e}`); }
}

async function runOnce(cmd) {
  const mid = cmd?.msg_id;
  if (!mid) return run(cmd);
  if (!seenFile) await ready().then(() => { if (!seenFile) loadSeen(); }, () => {});
  if (seen.has(mid)) { const r = await seen.get(mid); return { ...(r ?? {}), duplicate: true }; }
  seenDone[mid] = null;
  saveSeen();
  const p = run(cmd);
  seen.set(mid, p);
  p.then((r) => { seenDone[mid] = r ?? {}; saveSeen(); },
    () => { seen.delete(mid); delete seenDone[mid]; saveSeen(); });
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
    case "ui_answer": {
      const r = uiPending.get(f.id);
      if (r) r(f);
      return;
    }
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
