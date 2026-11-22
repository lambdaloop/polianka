// Real pi backend: opens or creates an AgentSession through the installed pi package
// (@earendil-works/pi-coding-agent). The package is found via --pi-pkg, $PI_PKG, or the
// global node_modules next to the running node binary.
import * as fs from "node:fs";
import * as path from "node:path";
import { createChildLoader, describeExtensions } from "./packages.mjs";

export function findPiPkg(explicit) {
  const cands = [explicit, process.env.PI_PKG,
    path.join(path.dirname(path.dirname(process.execPath)), "lib", "node_modules", "@earendil-works", "pi-coding-agent")];
  for (const c of cands) if (c && fs.existsSync(path.join(c, "dist", "index.js"))) return c;
  throw new Error("pi package not found (pass --pi-pkg or set PI_PKG)");
}

/** @returns {Promise<object>} a pi AgentSession (prompt/steer/followUp/abort/subscribe/sendCustomMessage/sessionFile/isStreaming) */
export async function open({ cwd, session, sessionId, sessionDir, piPkg, customTools = [], uiContext, extensions, noExtensions, projectTrusted, log }) {
  const pi = await import(path.join(findPiPkg(piPkg), "dist", "index.js"));
  const sm = session ? pi.SessionManager.open(session, sessionDir) : pi.SessionManager.create(cwd, sessionDir, { id: sessionId });
  const agentDir = pi.getAgentDir();
  // the user's pi packages (project ones when trusted), polianka never as a pi extension, quiet startup
  const { loader: resourceLoader, settings: settingsManager, dropped } = createChildLoader(pi, { cwd, agentDir, extensions, noExtensions, projectTrusted });
  await resourceLoader.reload();
  try { log?.(describeExtensions(resourceLoader.getExtensions?.(), dropped)); } catch {}
  const { session: s } = await pi.createAgentSession({ cwd, sessionManager: sm, resourceLoader, settingsManager, customTools });
  // headless: extension dialogs go to the edge as ui_request frames (rpc-mode semantics)
  if (uiContext && typeof s.bindExtensions === "function") await s.bindExtensions({ uiContext, mode: "rpc" });
  return s;
}
