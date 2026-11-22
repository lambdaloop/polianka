// Fake pi backend for tests: the AgentSession surface the host uses, no LLM.
// A prompt runs one turn that answers "echo: <text>". The session file is JSONL
// (one entry per message) so a restarted host resumes the transcript.
import * as fs from "node:fs";
import * as path from "node:path";
import { spawnSync } from "node:child_process";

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
      next = this.queue.shift() ?? null;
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
    m = /^ui:confirm\s*(.*)$/s.exec(text);
    if (m && this.ui) return `confirmed: ${await this.ui.confirm(m[1], "fake", { timeout: 5000 })}`;
    return `echo: ${text}`;
  }
  async steer(text) { this.queue.unshift(text); return "queued"; }
  async followUp(text) { this.queue.push(text); return "queued"; }
  async abort() { this.aborted = true; this.queue = []; }
  async sendCustomMessage(m, o = {}) {
    const text = typeof m.content === "string" ? m.content : JSON.stringify(m.content);
    if (this.isStreaming) return void this.queue.push(`[${m.customType}] ${text}`);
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
