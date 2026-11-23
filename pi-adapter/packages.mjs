// Which pi packages a pi host loads, and its settings (port of TS ext/host/packages.ts + host.ts helpers).
//
// A host loads the same pi packages as the user's own pi (agent dir settings.json `packages`, project
// packages when the project is trusted, auto-discovered extensions) plus `--extension` paths, unless
// `--no-extensions`. Polianka itself is never loaded as a pi extension here: the edge gives the host its
// tools (welcome_child), so a settings entry for the TS polianka-ext package or this repo's
// pi-adapter/extension.mjs (interactive pi) would register a second copy of every tool and connect twice.
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

export const POLIANKA_PKG = "polianka-ext";
export const ADAPTER_DIR = path.dirname(new URL(import.meta.url).pathname);
/** Forced on in a host: nothing about a package's update/changelog/startup display (non-interactive). */
export const CHILD_SETTINGS_OVERRIDES = { quietStartup: true, collapseChangelog: true };

const realOr = (p) => { try { return fs.realpathSync(p); } catch { return path.resolve(p); } };
const inside = (p, d) => p === d || p.startsWith(d.endsWith(path.sep) ? d : d + path.sep);
export const expandHome = (p) => (p === "~" || p.startsWith("~/") ? path.join(os.homedir(), p.slice(1)) : p);

/** The nearest package.json with a `name` at or above `file`: { name, root, rel }. */
export function packageOf(file) {
  const real = realOr(file);
  let dir = real;
  try { if (!fs.statSync(real).isDirectory()) dir = path.dirname(real); } catch { dir = path.dirname(real); }
  for (let i = 0; i < 8; i++) {
    try {
      const name = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8"))?.name;
      if (typeof name === "string" && name) return { name, root: dir, rel: path.relative(dir, real) };
    } catch {}
    const up = path.dirname(dir);
    if (up === dir) break;
    dir = up;
  }
  return null;
}

/** Any polianka extension: inside `ownDir` (this pi-adapter) or in a package named polianka-ext. */
export function isPoliankaPath(p, ownDir = ADAPTER_DIR) {
  const real = realOr(p);
  if (ownDir && inside(real, realOr(ownDir))) return true;
  return packageOf(real)?.name === POLIANKA_PKG;
}

/** A settings.json `packages` entry (string or {source}) that resolves to polianka. */
export function sourceIsPolianka(entry, baseDir, ownDir = ADAPTER_DIR) {
  const src = typeof entry === "string" ? entry : entry?.source;
  if (typeof src !== "string" || !src) return false;
  if (/^(git:|https?:|ssh:|git@)/.test(src)) return false;
  if (src.startsWith("npm:")) return src.slice(4).replace(/^(@?[^@]+)@.*$/, "$1") === POLIANKA_PKG;
  const abs = path.resolve(baseDir, expandHome(src));
  return fs.existsSync(abs) && isPoliankaPath(abs, ownDir);
}

/** A copy of pi settings without polianka package entries. */
export function dropPolianka(settings, baseDir, ownDir = ADAPTER_DIR) {
  if (!settings || !Array.isArray(settings.packages) || !settings.packages.some((e) => sourceIsPolianka(e, baseDir, ownDir))) return settings;
  return { ...settings, packages: settings.packages.filter((e) => !sourceIsPolianka(e, baseDir, ownDir)) };
}

/** One extension per (package, file), first wins, order kept; every polianka extension is dropped. */
export function dedupeExtensions(exts, ownDir = ADAPTER_DIR) {
  const keyOf = (e) => {
    const p = e.resolvedPath ?? e.path ?? "";
    if (!p || p.startsWith("<") || p.startsWith("builtin:")) return `x:${e.path ?? p}`;
    if (isPoliankaPath(p, ownDir)) return "polianka";
    const pkg = packageOf(p);
    return pkg ? `${pkg.name}:${pkg.rel}` : `f:${realOr(p)}`;
  };
  const keep = [], dropped = [], seen = new Set();
  for (const e of exts) {
    const k = keyOf(e);
    if (k === "polianka") dropped.push({ ext: e, why: "polianka tools come from the edge" });
    else if (seen.has(k)) dropped.push({ ext: e, why: `duplicate of ${k}` });
    else { seen.add(k); keep.push(e); }
  }
  return { keep, dropped };
}

/** pi's project-trust decision for `cwd` when the launcher passed none (trust store, else "nothing here needs trust"). */
export function resolveProjectTrusted(pi, cwd, agentDir, given) {
  if (typeof given === "boolean") return given;
  try {
    const d = new pi.ProjectTrustStore(agentDir).get(cwd);
    if (typeof d === "boolean") return d;
    return !pi.hasTrustRequiringProjectResources(cwd);
  } catch { return true; }
}

/** `--project-trusted yes|no` -> boolean, anything else undefined. */
export const parseTrust = (v) => (v === "yes" || v === "true" ? true : v === "no" || v === "false" ? false : undefined);

/** The host's settings: agent dir (+ project when trusted), polianka entries dropped, quiet overrides kept after reload. */
export function childSettings(pi, cwd, agentDir, trusted) {
  const s = pi.SettingsManager.create(cwd, agentDir, { projectTrusted: trusted });
  for (const [name, base] of [["getGlobalSettings", agentDir], ["getProjectSettings", path.join(cwd, ".pi")]]) {
    const orig = s[name]?.bind(s);
    if (orig) s[name] = () => dropPolianka(orig(), base);
  }
  const reload = s.reload?.bind(s);
  if (reload) s.reload = async () => { await reload(); s.applyOverrides?.(CHILD_SETTINGS_OVERRIDES); };
  s.applyOverrides?.(CHILD_SETTINGS_OVERRIDES);
  return s;
}

/** The host's resource loader: pi's discovery unless noExtensions, plus `extensions`, polianka never loaded. */
export function createChildLoader(pi, o) {
  const settings = childSettings(pi, o.cwd, o.agentDir, resolveProjectTrusted(pi, o.cwd, o.agentDir, o.projectTrusted));
  const dropped = [];
  const loader = new pi.DefaultResourceLoader({
    cwd: o.cwd, agentDir: o.agentDir, settingsManager: settings,
    additionalExtensionPaths: (o.extensions ?? []).filter((e) => !isPoliankaPath(e)), noExtensions: !!o.noExtensions,
    extensionsOverride: (r) => {
      const d = dedupeExtensions(r.extensions ?? []);
      dropped.splice(0, dropped.length, ...d.dropped.map((x) => `${x.ext.path} (${x.why})`));
      if (!d.dropped.length) return r;
      const gone = new Set(d.dropped.map((x) => x.ext.path));
      return { ...r, extensions: d.keep, errors: (r.errors ?? []).filter((e) => !gone.has(e.path)) };
    },
    ...boundOverrides(o.root ?? process.env.POLIANKA_PROJECT_ROOT, o.agentDir),
  });
  return { loader, settings, dropped };
}

/** B34 (TS fa2e340): drop context files / skills found above the project root (root, agentDir and ~/.agents kept). */
export function insideRoot(p, root, agentDir) {
  if (!root || !p) return true;
  const keep = [root, agentDir, process.env.HOME && `${process.env.HOME}/.agents`].filter(Boolean).map((d) => d.replace(/\/+$/, ""));
  return keep.some((d) => p === d || p.startsWith(d + "/"));
}

export function boundOverrides(root, agentDir) {
  if (!root) return {};
  return {
    agentsFilesOverride: (r) => ({ ...r, agentsFiles: (r.agentsFiles ?? []).filter((f) => insideRoot(f.path, root, agentDir)) }),
    skillsOverride: (r) => ({ ...r, skills: (r.skills ?? []).filter((k) => insideRoot(k.filePath, root, agentDir)) }),
  };
}

/** One log line: loaded extensions, dropped duplicates, load errors. */
export function describeExtensions(r, dropped = []) {
  const short = (p) => p.replace(/^.*\/node_modules\//, "").replace(/\/(src\/|dist\/|extensions\/)?index\.[cm]?[jt]s$/, "");
  const exts = r?.extensions ?? [], errs = r?.errors ?? [];
  return `extensions (${exts.length}): ${exts.map((e) => short(String(e.path))).join(", ")}` +
    (dropped.length ? `; dropped: ${dropped.join("; ")}` : "") +
    (errs.length ? `; load errors: ${errs.map((e) => `${short(String(e.path))}: ${e.error}`).join("; ")}` : "");
}

/**
 * Throttle for the fire-and-forget status/widget updates packages make on every message:
 * the same payload again is dropped, else at most one per `minMs` per key, the last one wins.
 */
export function makeFireThrottle(send, minMs = 1000) {
  const last = new Map();
  return (method, payload) => {
    if (method !== "setStatus" && method !== "setWidget") return send(method, payload);
    const key = `${method}:${String(payload.statusKey ?? payload.widgetKey ?? "")}`;
    const json = JSON.stringify(payload);
    const cur = last.get(key) ?? { at: 0, json: "" };
    if (cur.json === json && !cur.timer) return;
    if (cur.timer) clearTimeout(cur.timer);
    const emit = () => { last.set(key, { at: Date.now(), json }); send(method, payload); };
    const wait = cur.at + minMs - Date.now();
    if (wait <= 0) return emit();
    const timer = setTimeout(emit, wait);
    timer.unref?.();
    last.set(key, { ...cur, timer });
  };
}

// B84 (TS host/readonly-data.ts): sandboxed hosts mount the XDG data dir read-only; billion-context opens its
// session index there at load and exits the host when it cannot. Before packages load, point it at a writable dir.
export function dirWritable(dir) {
  try {
    fs.mkdirSync(dir, { recursive: true });
    const probe = path.join(dir, `.polianka-probe-${process.pid}`);
    fs.writeFileSync(probe, "");
    fs.unlinkSync(probe);
    return true;
  } catch { return false; }
}

export function billionContextDefaultDir(env = process.env) {
  return path.join(env.XDG_DATA_HOME || path.join(os.homedir(), ".local", "share"), "billion-context", "sessions");
}

/** Sets env.BILI_SESSIONS_DIR to a writable dir when the default is read-only; returns it, or null when nothing was needed. */
export function redirectReadonlyPackageData({ sessionDir, env = process.env, log = () => {}, writable = dirWritable } = {}) {
  if (env.BILI_SESSIONS_DIR) return null;
  const def = billionContextDefaultDir(env);
  if (writable(def)) return null;
  const candidates = [sessionDir ? path.join(sessionDir, "billion-context", "sessions") : "",
    path.join(os.tmpdir(), `polianka-billion-context-${process.pid}`, "sessions")].filter(Boolean);
  for (const dir of candidates) {
    if (!writable(dir)) continue;
    env.BILI_SESSIONS_DIR = dir;
    log(`billion-context data dir ${def} is read-only: its session index goes to ${dir} instead`);
    return dir;
  }
  log(`billion-context data dir ${def} is read-only and no writable fallback was found`);
  return null;
}


// ---- host lifecycle helpers (TS host.ts / survive.ts / signal-trace.ts / readonly-data.ts) ----

/** Custom message types the root injects that must not show in the pi transcript (TS host.ts HIDDEN_TYPES). */
export const HIDDEN_TYPES = new Set(["polianka.skill_nudge", "polianka.watch_nudge", "polianka.ledger_refresh", "polianka.untriaged"]);

/** display flag for a deliver frame: explicit f.display wins, else hidden types / details.display=false are hidden. */
export function deliverDisplay(f) {
  if (f?.display !== undefined && f?.display !== null) return !!f.display;
  return !(f?.details?.display === false || HIDDEN_TYPES.has(f?.customType));
}

/** exit code for a signal death, so the edge reports it truthfully (143 / 130, never 0). */
export function signalExitCode(sig) {
  return { SIGTERM: 143, SIGINT: 130, SIGHUP: 129 }[sig] ?? 1;
}

/** waits until the session is idle (pi's waitForIdle, else polls isStreaming). */
export async function waitIdle(s, { pollMs = 20 } = {}) {
  if (!s) return;
  if (typeof s.waitForIdle === "function") return void (await s.waitForIdle());
  while (s.isStreaming) await new Promise((r) => setTimeout(r, pollMs));
}

const frameLines = (stack) => String(stack ?? "").split("\n").filter((l) => /^\s+at /.test(l)).filter((l) => !/node:internal|\(node:|^\s+at node:/.test(l));

/** true when every non-internal frame is in a node_modules package and none is in the adapter's own code. */
export function isThirdPartyFailure(err, own = ADAPTER_DIR) {
  const frames = frameLines(typeof err?.stack === "string" ? err.stack : "");
  if (!frames.length) return false;
  const mine = (l) => l.includes(own + path.sep) && !l.includes(`${path.sep}node_modules${path.sep}`);
  return frames.some((l) => /[\\/]node_modules[\\/]/.test(l)) && !frames.some(mine);
}

/** a package's background error must not kill the host: survive third-party failures, die(1) on our own. */
export function installSurvivalHandlers(log, die, target = process) {
  target.on("unhandledRejection", (reason) => {
    if (isThirdPartyFailure(reason)) return log(`survived a rejection from a package: ${String(reason?.message ?? reason).split("\n")[0]}`);
    log(`unhandled rejection: ${reason?.stack ?? reason}`);
    die(1);
  });
  target.on("uncaughtException", (err) => {
    if (isThirdPartyFailure(err)) return log(`survived an exception from a package: ${String(err?.message ?? err).split("\n")[0]}`);
    log(`${err?.stack ?? err}`);
    die(1);
  });
}

/** Wrap target.exit so a nonzero exit requested by billion-context's own code throws instead of killing the host. */
export function guardPackageExit(log, target = process, pkg = "billion-context") {
  const real = target.exit;
  const re = new RegExp(`[\\\\/]node_modules[\\\\/]${pkg}[\\\\/]`);
  target.exit = (code) => {
    const c = code ?? process.exitCode ?? 0;
    const frames = frameLines(new Error().stack).filter((l) => !/packages\.mjs/.test(l));
    if (c !== 0 && frames[0] && re.test(frames[0])) {
      log(`blocked process.exit(${c}) from ${pkg}: the host keeps running`);
      const err = new Error(`process.exit(${c}) blocked: requested by ${pkg}`);
      err.stack = `${err.name}: ${err.message}\n${frames.filter((l) => /[\\/]node_modules[\\/]/.test(l)).join("\n")}`;
      throw err;
    }
    return real.call(target, code);
  };
  return () => { target.exit = real; };
}
