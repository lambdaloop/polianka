#!/usr/bin/env node
// Polianka pi host: runs one pi AgentSession and connects it to the local edge
// (local.json over a Unix socket). The edge's Pi.Conn owns the topic; this
// process owns only the pi session. Restartable: with --session (or the
// session_file the edge returns in welcome_child) it reopens the transcript.
//
//   node host.mjs --session-id ID --sock PATH [--session FILE] [--backend pi|fake|MODULE]
//                 [--session-dir DIR] [--pi-pkg DIR] [--extension PATH]... [--no-extensions]
//                 [--project-trusted yes|no]
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { pathToFileURL } from "node:url";
import { EdgeClient } from "./edge-client.mjs";
import { deliverDisplay, guardPackageExit, installSurvivalHandlers, makeFireThrottle, parseTrust, redirectReadonlyPackageData, signalExitCode, waitIdle } from "./packages.mjs";

function parseArgs(argv) {
  const a = {};
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i];
    if (!k.startsWith("--")) continue;
    const key = k.slice(2).replace(/-([a-z])/g, (_, c) => c.toUpperCase());
    const v = argv[i + 1];
    const val = v === undefined || v.startsWith("--") ? true : (i++, v);
    // repeatable flags (--extension A --extension B) collect into a list
    a[key] = key in a && key === "extension" ? [].concat(a[key], val) : key === "extension" ? [val] : val;
  }
  return a;
}

const args = parseArgs(process.argv.slice(2));
const piToken = process.env.POLIANKA_PI_TOKEN ?? null;
delete process.env.POLIANKA_PI_TOKEN;
const log = (m) => process.stderr.write(`[pi-host ${process.pid}] ${m}\n`);
// a package's background error must not kill the session; billion-context's process.exit(1) on EROFS must not either
installSurvivalHandlers(log, (code) => shutdown(code));
guardPackageExit(log);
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
    isCompacting: !!session?.isCompacting,
    pendingMessageCount: (session?.getSteeringMessages?.()?.length ?? 0) + (session?.getFollowUpMessages?.()?.length ?? 0) + held.length,
    heldMessageCount: held.length + heldDeliver.length,
  };
}

// Messages that arrive while pi compacts are held and sent when it ends (pi's own TUI does the same):
// a prompt then throws "Cannot submit a prompt while compaction is in progress", and a steer queued with
// no turn running waits for some later prompt. Either way it was lost while the command said "handled".
let held = []; // {as, message, images}
let heldDeliver = [];
async function flushHeld(willRetry) {
  const msgs = held;
  held = [];
  if (!msgs.length) return;
  try {
    let i = 0;
    if (!willRetry && !session.isStreaming) {
      // nothing runs after a plain compaction: the first held message starts the turn, the rest queue behind it
      const first = msgs[0];
      session.prompt(first.message, { images: first.images, source: "rpc" }).catch((e) => log(`held prompt failed: ${e?.message ?? e}`));
      await new Promise((r) => setImmediate(r));
      i = 1;
    }
    for (; i < msgs.length; i++) {
      const m = msgs[i];
      if (m.as === "follow_up") await session.followUp(m.message, m.images);
      else await session.steer(m.message, m.images);
    }
  } catch (e) {
    log(`held messages failed: ${e?.message ?? e}`);
    held = msgs.concat(held); // never drop them: they go out with the next compaction end
  }
}
function hold(as, cmd) {
  held.push({ as, message: cmd.message, images: cmd.images });
  return { disposition: "queued", held: true };
}

const edge = new EdgeClient({
  sock: args.sock,
  log,
  hello: () => ({ t: "hello_child", session_id: args.sessionId, ...(piToken ? { token: piToken } : {}), pid: process.pid, cwd: process.cwd(), session_file: session?.sessionFile ?? args.session ?? null }),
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
    // the edge retires a dialog the host gave up on (C23)
    const giveUp = () => { edge.send({ t: "ui_cancelled", id }); done(dflt); };
    const onAbort = giveUp;
    const t = setTimeout(giveUp, opts?.timeout ?? UI_TIMEOUT_MS);
    opts?.signal?.addEventListener?.("abort", onAbort, { once: true });
    uiPending.set(id, (r) => done(parse(r ?? {})));
    edge.send({ t: "ui_request", id, ...req, timeout: opts?.timeout ?? UI_TIMEOUT_MS });
  });
}
// status/widget updates are throttled per key (packages send them on every message)
const FIRE_MIN_MS = Number(process.env.POLIANKA_FIRE_MIN_MS ?? 1000);
const fireThrottled = makeFireThrottle((method, payload) => edge.send({ t: "ui_request", id: randomUUID(), method, ...payload }), FIRE_MIN_MS);
const fire = ({ method, ...payload }) => fireThrottled(method, payload);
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
  redirectReadonlyPackageData({ sessionDir: args.sessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR, log });
  session = await backend.open({
    cwd: process.cwd(), session: args.session ?? w.session_file ?? undefined, sessionId: args.sessionId,
    sessionDir: args.sessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR, piPkg: args.piPkg,
    customTools: edgeTools(w.tools), uiContext,
    extensions: args.extension ?? [], noExtensions: !!args.noExtensions, projectTrusted: parseTrust(args.projectTrusted), log,
  });
  loadSeen();
  session.subscribe((ev) => {
    if (ev.type === "compaction_start" || ev.type === "compaction_end") log(`${ev.type}${held.length ? ` (${held.length} held)` : ""}`);
    if (ev.type === "compaction_end")
      setTimeout(() => { void flushHeld(!!ev.willRetry); const d = heldDeliver; heldDeliver = []; for (const f of d) void deliver(f); }, 0);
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

const ABORT_QUICK_MS = Number(process.env.POLIANKA_ABORT_QUICK_MS ?? 5000);

async function run(cmd) {
  const s = await ready();
  switch (cmd.type) {
    case "prompt": {
      if (s.isCompacting) return hold("prompt", cmd);
      if (s.isStreaming) return { disposition: await s.followUp(cmd.message, cmd.images) };
      let failed = null;
      s.prompt(cmd.message, { images: cmd.images, source: "rpc" }).catch((e) => { failed = e ?? new Error("prompt failed"); log(`prompt failed: ${e?.message ?? e}`); });
      await new Promise((r) => setImmediate(r));
      if (failed) throw failed; // refused up front (no model, ...): the edge says so instead of "handled"
      return { disposition: "handled" };
    }
    case "steer":
      if (s.isCompacting) return hold("steer", cmd);
      if (s.isStreaming) return { disposition: await s.steer(cmd.message, cmd.images) };
      void s.prompt(cmd.message, { source: "rpc" }).catch(() => {});
      return { disposition: "handled" };
    case "follow_up":
      if (s.isCompacting) return hold("follow_up", cmd);
      if (s.isStreaming) return { disposition: await s.followUp(cmd.message, cmd.images) };
      void s.prompt(cmd.message, { source: "rpc" }).catch(() => {});
      return { disposition: "handled" };
    case "abort": {
      // answers within 5 s even when pi is still unwinding a long tool
      const done = s.abort().then(() => true);
      const quick = await Promise.race([done, new Promise((r) => setTimeout(() => r(false), ABORT_QUICK_MS))]);
      if (!quick) done.catch((e) => log(`abort: ${e?.message ?? e}`));
      return { aborted: true, ...(quick ? {} : { unwinding: true }) };
    }
    case "clear_queue": {
      const q = s.clearQueue?.() ?? { steering: [], followUp: [] };
      // held (compaction) messages are queued too: clearing returns them as well
      for (const h of held.splice(0)) (h.as === "follow_up" ? q.followUp : q.steering).push(h.message);
      return q;
    }
    case "send_now": {
      // the queued messages wait behind a long step: end the step and run them at once
      const q = s.clearQueue?.() ?? { steering: [], followUp: [] };
      const msgs = [...(q.steering ?? []), ...(q.followUp ?? []), ...held.splice(0).map((h) => h.message)];
      if (!msgs.length) return { sent: false, reason: "nothing queued" };
      if (s.isCompacting) { for (const m of msgs) held.push({ as: "steer", message: m }); return { sent: false, reason: "compacting", count: msgs.length }; }
      try {
        await s.abort();
        s.prompt(msgs[0], { source: "rpc" }).catch((e) => log(`send_now prompt failed: ${e?.message ?? e}`));
        await new Promise((r) => setImmediate(r));
        for (const m of msgs.slice(1)) await s.steer(m);
        return { sent: true, count: msgs.length };
      } catch (e) {
        log(`send_now failed: ${e?.message ?? e}`);
        for (const m of msgs) await s.followUp(m).catch(() => {}); // never drop what was written
        throw e;
      }
    }
    case "set_model": {
      const m = s.modelRuntime?.getModel?.(cmd.provider, cmd.modelId) ?? s.modelRegistry?.find?.(cmd.provider, cmd.modelId);
      if (!m) throw new Error(`unknown model ${cmd.provider}/${cmd.modelId}`);
      await s.setModel(m);
      if (cmd.level != null) s.setThinkingLevel(cmd.level);
      return { model: `${s.model?.provider}/${s.model?.id}`, level: s.thinkingLevel ?? null };
    }
    case "set_thinking_level":
      s.setThinkingLevel(cmd.level);
      return { level: s.thinkingLevel };
    case "compact":
      if (s.isCompacting) return { started: false, reason: "already compacting" };
      void s.compact(cmd.customInstructions).catch((e) => log(`compact: ${e?.message ?? e}`));
      return { started: true };
    case "get_session_stats":
      return { ...(s.getSessionStats?.() ?? {}), contextUsage: s.getContextUsage?.() ?? null };
    case "get_available_models": {
      const ms = s.modelRuntime?.getAvailableSnapshot?.() ?? s.modelRegistry?.getAvailable?.() ?? [];
      return { models: ms.map((m) => ({ provider: m.provider, id: m.id, name: m.name ?? null })), current: state().model };
    }
    case "get_messages":
      return { messages: s.messages ?? [] };
    case "get_state":
      return state();
    case "get_entries": {
      const all = s.sessionManager?.getBranch?.() ?? s.sessionManager?.getEntries?.() ?? [];
      if (cmd.since) {
        const i = all.findIndex((e) => e.id === cmd.since);
        return { total: all.length, entries: i >= 0 ? all.slice(i + 1) : all };
      }
      const n = Math.max(0, Math.min(Number(cmd.limit ?? 50), 500));
      return { total: all.length, entries: all.slice(-n) };
    }
    case "shutdown":
      // like TS host: let the running turn finish unless forced
      if (!cmd.force) await waitIdle(s);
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

async function deliver(f) {
  try {
    const s = await ready();
    // a custom message that arrives while pi compacts is held and sent when it ends
    if (s.isCompacting) { heldDeliver.push(f); return; }
    await s.sendCustomMessage(
      { customType: f.customType, content: f.content, display: deliverDisplay(f), details: { ...(f.details ?? {}), msg_id: f.msg_id } },
      { deliverAs: f.deliverAs ?? (s.isStreaming ? "steer" : "followUp"), triggerTurn: f.triggerTurn ?? true },
    );
    edge.send({ t: "delivered", msg_id: f.msg_id, at: new Date().toISOString() });
  } catch (e) { log(`deliver failed: ${e?.message ?? e}`); }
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
      return deliver(f);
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

// a signal death is reported truthfully (143 / 130), never as a clean exit
for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => { log(`received ${sig}`); shutdown(signalExitCode(sig)); });
// launched by the edge (Polianka.Pi.Adapter): stdin is the port pipe, EOF means the owner is gone
if (args.exitOnStdinEof) {
  process.stdin.on("end", () => { log("stdin closed, owner gone"); shutdown(0); });
  process.stdin.on("error", () => shutdown(0));
  process.stdin.resume();
}
edge.connect();
