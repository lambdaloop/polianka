// Polianka pi extension (in-process, for an interactive `pi` the user runs):
// connects the running pi session to the local edge as its adapter, like
// host.mjs does for headless sessions. Load with `pi -e pi-adapter/extension.mjs`
// (or list it in pi settings). Env: POLIANKA_SOCK (edge socket, default
// $XDG_RUNTIME_DIR/polianka/edge.sock), POLIANKA_SESSION_ID (the Pi.Conn id the
// edge started for this topic; without it the extension stays inert).
//
// It forwards pi events as pi_event (tool_call, tool_result, message_end,
// input, turn_end, agent_settled), asks the edge to gate tool calls (decide), and
// shows edge `deliver` frames in the session as custom messages.
import * as path from "node:path";
import { EdgeClient } from "./edge-client.mjs";

export default function polianka(pi) {
  const sid = process.env.POLIANKA_SESSION_ID;
  const piToken = process.env.POLIANKA_PI_TOKEN ?? null;
  delete process.env.POLIANKA_PI_TOKEN;
  if (!sid) return;
  const sock = process.env.POLIANKA_SOCK ?? path.join(process.env.XDG_RUNTIME_DIR ?? "/tmp", "polianka", "edge.sock");
  let sessionFile = null;
  const edge = new EdgeClient({
    sock,
    log: (m) => process.env.POLIANKA_DEBUG && process.stderr.write(`[polianka] ${m}\n`),
    hello: () => ({ t: "hello_child", session_id: sid, ...(piToken ? { token: piToken } : {}), pid: process.pid, cwd: process.cwd(), session_file: sessionFile }),
    onRefused: () => edge.close(),
    onFrame: (f) => {
      if (f.t === "deliver") {
        pi.sendMessage?.({ customType: f.customType, content: f.content, display: f.display ?? true, details: { msg_id: f.msg_id } },
          { deliverAs: f.deliverAs ?? "followUp", triggerTurn: f.triggerTurn ?? true });
        edge.send({ t: "delivered", msg_id: f.msg_id, at: new Date().toISOString() });
      } else if (f.t === "ping") edge.send({ t: "pong" });
    },
  });

  const ev = (kind, meta = {}) => edge.send({ t: "pi_event", kind, meta });

  pi.on("session_start", (_e, ctx) => {
    sessionFile = ctx?.sessionManager?.getSessionFile?.() ?? null;
    edge.connect();
  });
  pi.on("tool_call", async (e) => {
    ev("tool_call", { tool: e.toolName, id: e.toolCallId });
    // sandboxed sessions: the kernel sandbox is the guard, no per-call hub gate
    if (process.env.POLIANKA_SANDBOX) return;
    try {
      const r = await edge.request({ t: "decide", hook: "tool_call", payload: { tool: e.toolName, input: e.input } }, 3000);
      if (r.decision?.block) return { block: true, reason: r.decision.reason ?? "blocked by polianka" };
    } catch { /* edge away or slow: never block pi on polianka */ }
  });
  pi.on("tool_result", (e) => ev("tool_result", { tool: e.toolName, id: e.toolCallId, is_error: !!e.isError }));
  pi.on("message_end", (e) => ev("message_end", { role: e.message?.role }));
  pi.on("input", (e) => ev("input", { source: e.source }));
  pi.on("turn_end", () => ev("turn_end"));
  pi.on("agent_end", () => ev("agent_settled"));
  pi.on("session_shutdown", () => edge.close());
}
