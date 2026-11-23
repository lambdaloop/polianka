// Fake pi backend for tests: the AgentSession surface the host uses, no LLM.
// A prompt runs one turn that answers "echo: <text>". The session file is JSONL
// (one entry per message) so a restarted host resumes the transcript.
import * as fs from "node:fs";
import * as path from "node:path";
import { spawnSync } from "node:child_process";

const FAKE_MODELS = [
  { provider: "fake", id: "echo", name: "Fake echo" },
  { provider: "fake", id: "echo-2", name: "Fake echo 2" },
];

class FakeSession {
  constructor(file, entries, tools = [], ui = null) {
    this.tools = new Map(tools.map((t) => [t.name, t]));
    this.ui = ui;
    this.sessionFile = file;
    this.sessionId = path.basename(file, ".jsonl");
    this.entries = entries;
    this.subs = new Set();
    this.isStreaming = false;
    this.isCompacting = false;
    this.queue = [];
    this.aborted = false;
    this.model = { provider: "fake", id: "echo", name: "Fake echo" };
    this.thinkingLevel = "off";
    this.sessionManager = { getEntries: () => this.entries, getBranch: () => this.entries, getSessionName: () => null };
  }
  subscribe(f) { this.subs.add(f); return () => this.subs.delete(f); }
  #emit(ev) { for (const f of this.subs) f(ev); }
  #append(role, content, extra = {}) {
    const e = { type: "message", id: `e${this.entries.length + 1}`, message: { role, content, ...extra } };
    this.entries.push(e);
    fs.appendFileSync(this.sessionFile, JSON.stringify(e) + "\n");
    return e.message;
  }
  async prompt(text) {
    if (this.isCompacting) throw new Error("Cannot submit a prompt while compaction is in progress");
    if (process.env.FAKE_PI_REFUSE) throw new Error(process.env.FAKE_PI_REFUSE); // refused up front (no model, ...)
    if (this.isStreaming) return this.followUp(text);
    this.isStreaming = true;
    this.aborted = false;
    this.#emit({ type: "agent_start" });
    let next = text;
    while (next != null) {
      this.#emit({ type: "turn_start" });
      const u = this.#append("user", next);
      this.#emit({ type: "message_start", message: u });
      this.#emit({ type: "message_end", message: u });
      await new Promise((r) => setTimeout(r, Number(process.env.FAKE_PI_DELAY_MS ?? 20)));
      if (this.aborted) break;
      const a = this.#append("assistant", await this.#answer(next), { stopReason: "stop" });
      this.#emit({ type: "message_update", message: a });
      this.#emit({ type: "message_end", message: a });
      this.#emit({ type: "turn_end", message: a });
      next = this.queue.shift()?.text ?? null;
    }
    this.isStreaming = false;
    this.#emit({ type: "agent_end" });
    this.#emit({ type: "agent_settled" });
  }
  // "tool:NAME {json}" runs a registered custom tool, "ui:confirm TITLE" asks the UI; else echo
  async #answer(text) {
    let m = /^tool:(\S+)\s*(.*)$/s.exec(text);
    if (m) {
      const t = this.tools.get(m[1]);
      if (!t) return `no tool ${m[1]}`;
      const id = `tc${this.entries.length}`;
      this.#emit({ type: "tool_execution_start", toolCallId: id, toolName: t.name });
      try {
        const r = await t.execute(id, m[2] ? JSON.parse(m[2]) : {}, undefined, undefined, {});
        this.#emit({ type: "tool_execution_end", toolCallId: id, toolName: t.name, isError: false });
        return `tool ${t.name}: ${r.content.map((c) => c.text).join("")}`;
      } catch (e) {
        this.#emit({ type: "tool_execution_end", toolCallId: id, toolName: t.name, isError: true });
        return `tool ${t.name} error: ${e.message}`;
      }
    }
    // "sh:CMD" stands in for pi's bash tool: a child process of the host (inside its sandbox)
    m = /^sh:(.*)$/s.exec(text);
    if (m) {
      const r = spawnSync("sh", ["-c", m[1]], { encoding: "utf8" });
      return `sh exit=${r.status}: ${(r.stdout ?? "") + (r.stderr ?? "")}`.trim();
    }
    // "ui:status N" sets one status key N times in a burst (as packages do on every message)
    m = /^ui:status\s+(\d+)$/.exec(text);
    if (m && this.ui) { for (let i = 1; i <= Number(m[1]); i++) this.ui.setStatus("fake", `s${i}`); return `status x${m[1]}`; }
    // "ui:confirm@MS TITLE" uses a MS dialog timeout; "ui:select A|B TITLE" offers plain-string options
    m = /^ui:confirm(?:@(\d+))?\s*(.*)$/s.exec(text);
    if (m && this.ui) return `confirmed: ${await this.ui.confirm(m[2], "fake", { timeout: Number(m[1] ?? 5000) })}`;
    m = /^ui:select\s+(\S+)\s*(.*)$/s.exec(text);
    if (m && this.ui) return `selected: ${await this.ui.select(m[2], m[1].split("|"), { timeout: 5000 })}`;
    return `echo: ${text}`;
  }
  // a steer goes ahead of follow-ups (after earlier steers); both run when the current turn ends
  async steer(text) {
    const i = this.queue.findIndex((q) => q.kind !== "steer");
    this.queue.splice(i < 0 ? this.queue.length : i, 0, { kind: "steer", text });
    return "queued";
  }
  async followUp(text) { this.queue.push({ kind: "followUp", text }); return "queued"; }
  getSteeringMessages() { return this.queue.filter((q) => q.kind === "steer").map((q) => q.text); }
  getFollowUpMessages() { return this.queue.filter((q) => q.kind === "followUp").map((q) => q.text); }
  clearQueue() {
    const r = { steering: this.getSteeringMessages(), followUp: this.getFollowUpMessages() };
    this.queue = [];
    return r;
  }
  async abort() {
    this.aborted = true;
    this.queue = [];
    // FAKE_PI_ABORT_MS: a long tool that takes this long to unwind
    await new Promise((r) => setTimeout(r, Number(process.env.FAKE_PI_ABORT_MS ?? 0)));
    // like pi: abort resolves once the run has unwound
    const deadline = Date.now() + 5000;
    while (this.isStreaming && Date.now() < deadline) await new Promise((r) => setTimeout(r, 5));
  }
  // compaction: FAKE_PI_COMPACT_MS long; prompts are refused meanwhile (as in pi)
  async compact(customInstructions) {
    if (this.isCompacting) throw new Error("already compacting");
    this.isCompacting = true;
    this.#emit({ type: "compaction_start", reason: "manual" });
    await new Promise((r) => setTimeout(r, Number(process.env.FAKE_PI_COMPACT_MS ?? 300)));
    this.#append("compactionSummary", `summary${customInstructions ? `: ${customInstructions}` : ""}`);
    this.isCompacting = false;
    this.#emit({ type: "compaction_end", reason: "manual", aborted: false, willRetry: false });
  }
  get modelRuntime() {
    const all = FAKE_MODELS;
    return { getModel: (p, id) => all.find((m) => m.provider === p && m.id === id), getAvailableSnapshot: () => all };
  }
  async setModel(m) { this.model = m; }
  setThinkingLevel(l) { this.thinkingLevel = l; }
  getSessionStats() {
    const msgs = this.entries.filter((e) => e.type === "message");
    return {
      sessionFile: this.sessionFile, sessionId: this.sessionId,
      userMessages: msgs.filter((e) => e.message.role === "user").length,
      assistantMessages: msgs.filter((e) => e.message.role === "assistant").length,
      totalMessages: msgs.length, tokens: { input: 0, output: 0, total: 0 }, cost: 0,
    };
  }
  getContextUsage() { return { tokens: 0, contextWindow: 1000, percent: 0 }; }
  get messages() { return this.entries.filter((e) => e.type === "message").map((e) => e.message); }
  async sendCustomMessage(m, o = {}) {
    const text = typeof m.content === "string" ? m.content : JSON.stringify(m.content);
    if (this.isCompacting) throw new Error("Cannot send while compaction is in progress");
    if (this.isStreaming) return void this.queue.push({ kind: "steer", text: `[${m.customType}] ${text}` });
    if (o.triggerTurn !== false) void this.prompt(`[${m.customType}] ${text}`);
    else this.#append("custom", text, { customType: m.customType });
  }
  dispose() {}
}

export async function open({ cwd, session, sessionId, sessionDir, customTools = [], uiContext = null }) {
  let file = session;
  let entries = [];
  if (file && fs.existsSync(file)) {
    entries = fs.readFileSync(file, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
  } else {
    const dir = sessionDir ?? path.join(cwd, ".fake-pi-sessions");
    fs.mkdirSync(dir, { recursive: true });
    file ??= path.join(dir, `${sessionId}.jsonl`);
    fs.writeFileSync(file, "");
  }
  return new FakeSession(file, entries, customTools, uiContext);
}
