// node --test: pi-adapter/packages.mjs (extension dedupe, polianka drop, settings, trust, fire throttle)
import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as P from "../../pi-adapter/packages.mjs";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "ppkg-"));
const pkg = (dir, name) => { fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify({ name })); fs.writeFileSync(path.join(dir, "index.ts"), ""); return dir; };
const tsPoli = pkg(path.join(tmp, "polianka-ext-live", "ext"), "polianka-ext");
const other = pkg(path.join(tmp, "node_modules", "pi-zulip-brain"), "pi-zulip-brain");
const other2 = pkg(path.join(tmp, "copy", "pi-zulip-brain"), "pi-zulip-brain");

test("settings: polianka package entries are dropped, others kept", () => {
  const s = { packages: [tsPoli, "npm:polianka-ext@1.2", { source: other }, "npm:pi-foo", "git:github.com/x/polianka-ext"], theme: "dark" };
  const d = P.dropPolianka(s, tmp);
  assert.deepEqual(d.packages, [{ source: other }, "npm:pi-foo", "git:github.com/x/polianka-ext"]);
  assert.equal(d.theme, "dark");
  const clean = { packages: ["npm:pi-foo"] };
  assert.equal(P.dropPolianka(clean, tmp), clean);
  assert.equal(P.dropPolianka(undefined, tmp), undefined);
});

test("this repo's pi-adapter counts as polianka", () => {
  assert.ok(P.isPoliankaPath(path.join(P.ADAPTER_DIR, "extension.mjs")));
  assert.ok(!P.isPoliankaPath(other));
});

test("extensions: polianka dropped, same package file loaded once, order kept", () => {
  const exts = [
    { path: path.join(other, "index.ts") },
    { path: path.join(tsPoli, "index.ts") },
    { path: path.join(P.ADAPTER_DIR, "extension.mjs") },
    { path: path.join(other2, "index.ts") },
    { path: "<inline>" },
  ];
  const { keep, dropped } = P.dedupeExtensions(exts);
  assert.deepEqual(keep.map((e) => e.path), [exts[0].path, "<inline>"]);
  assert.equal(dropped.length, 3);
  assert.match(dropped[2].why, /duplicate of pi-zulip-brain:index.ts/);
  assert.match(P.describeExtensions({ extensions: keep, errors: [] }, ["x (y)"]), /extensions \(2\).*dropped: x \(y\)/);
});

test("project trust: given wins, else trust store, else needs-trust check, errors trust", () => {
  const pi = (stored, needs) => ({ ProjectTrustStore: class { get() { return stored; } }, hasTrustRequiringProjectResources: () => needs });
  assert.equal(P.resolveProjectTrusted(pi(true, true), tmp, tmp, false), false);
  assert.equal(P.resolveProjectTrusted(pi(false, false), tmp, tmp), false);
  assert.equal(P.resolveProjectTrusted(pi(undefined, true), tmp, tmp), false);
  assert.equal(P.resolveProjectTrusted(pi(undefined, false), tmp, tmp), true);
  assert.equal(P.resolveProjectTrusted({}, tmp, tmp), true);
  assert.equal(P.parseTrust("yes"), true);
  assert.equal(P.parseTrust("no"), false);
  assert.equal(P.parseTrust(undefined), undefined);
});

test("child loader: trust, quiet overrides (also after reload), polianka dropped from settings and loaded extensions", async () => {
  let created, loaderOpts, overrides = [];
  const fakePi = {
    ProjectTrustStore: class { get() { return undefined; } },
    hasTrustRequiringProjectResources: () => true,
    SettingsManager: { create: (cwd, agentDir, o) => { created = o; return {
      getGlobalSettings: () => ({ packages: [tsPoli, "npm:pi-foo"] }),
      getProjectSettings: () => ({ packages: ["npm:polianka-ext"] }),
      reload: async () => {}, applyOverrides: (x) => overrides.push(x) }; } },
    DefaultResourceLoader: class { constructor(o) { loaderOpts = o; } },
  };
  const { settings, dropped } = P.createChildLoader(fakePi, { cwd: tmp, agentDir: tmp, extensions: [path.join(P.ADAPTER_DIR, "extension.mjs"), "/x/e.ts"], noExtensions: true });
  assert.deepEqual(created, { projectTrusted: false });
  assert.deepEqual(settings.getGlobalSettings().packages, ["npm:pi-foo"]);
  assert.deepEqual(settings.getProjectSettings().packages, []);
  assert.deepEqual(loaderOpts.additionalExtensionPaths, ["/x/e.ts"]);
  assert.equal(loaderOpts.noExtensions, true);
  await settings.reload();
  assert.equal(overrides.length, 2);
  assert.deepEqual(overrides[1], P.CHILD_SETTINGS_OVERRIDES);
  const r = loaderOpts.extensionsOverride({ extensions: [{ path: path.join(tsPoli, "index.ts") }, { path: "/x/e.ts" }], errors: [{ path: path.join(tsPoli, "index.ts"), error: "dup tool" }] });
  assert.deepEqual(r.extensions.map((e) => e.path), ["/x/e.ts"]);
  assert.deepEqual(r.errors, []);
  assert.equal(dropped.length, 1);
});

test("fire throttle: repeats dropped, bursts coalesce to the last value, other methods pass", async () => {
  const sent = [];
  const fire = P.makeFireThrottle((m, p) => sent.push([m, p.statusText ?? p.message]), 50);
  fire("setStatus", { statusKey: "a", statusText: "1" });
  fire("setStatus", { statusKey: "a", statusText: "1" });
  for (let i = 2; i <= 9; i++) fire("setStatus", { statusKey: "a", statusText: String(i) });
  fire("setStatus", { statusKey: "b", statusText: "x" });
  fire("notify", { message: "hi" });
  fire("notify", { message: "hi" });
  assert.deepEqual(sent, [["setStatus", "1"], ["setStatus", "x"], ["notify", "hi"], ["notify", "hi"]]);
  await new Promise((r) => setTimeout(r, 120));
  assert.deepEqual(sent.slice(4), [["setStatus", "9"]]);
});

test("B34: context files and skills above the project root are dropped", () => {
  const o = P.boundOverrides("/w/proj", "/home/u/.pi/agent");
  const a = o.agentsFilesOverride({ agentsFiles: [{ path: "/w/AGENTS.md" }, { path: "/w/proj/AGENTS.md" }, { path: "/home/u/.pi/agent/AGENTS.md" }] });
  assert.deepEqual(a.agentsFiles.map((f) => f.path), ["/w/proj/AGENTS.md", "/home/u/.pi/agent/AGENTS.md"]);
  const k = o.skillsOverride({ skills: [{ filePath: "/w/.pi/skills/x/SKILL.md" }, { filePath: "/w/proj/.pi/skills/y/SKILL.md" }], diagnostics: [] });
  assert.deepEqual(k.skills.map((s) => s.filePath), ["/w/proj/.pi/skills/y/SKILL.md"]);
  assert.deepEqual(P.boundOverrides(undefined, "/a"), {});
});

test("B84: a read-only billion-context data dir is redirected to the session dir", () => {
  const env = { XDG_DATA_HOME: "/ro" };
  const sd = path.join(tmp, "sess");
  const ro = (d) => !d.startsWith("/ro");
  assert.equal(P.redirectReadonlyPackageData({ sessionDir: sd, env, writable: ro }), path.join(sd, "billion-context", "sessions"));
  assert.equal(env.BILI_SESSIONS_DIR, path.join(sd, "billion-context", "sessions"));
  assert.equal(P.redirectReadonlyPackageData({ sessionDir: sd, env, writable: ro }), null);
  assert.equal(P.redirectReadonlyPackageData({ env: { XDG_DATA_HOME: tmp }, writable: () => true }), null);
});

test("deliver: hidden types and details.display=false are hidden, explicit display wins", () => {
  assert.equal(P.deliverDisplay({ customType: "polianka.skill_nudge" }), false);
  assert.equal(P.deliverDisplay({ customType: "polianka.ledger_refresh" }), false);
  assert.equal(P.deliverDisplay({ customType: "polianka.wake", details: { display: false } }), false);
  assert.equal(P.deliverDisplay({ customType: "polianka.wake" }), true);
  assert.equal(P.deliverDisplay({ customType: "polianka.skill_nudge", display: true }), true);
});

test("signal exit codes are never 0", () => {
  assert.equal(P.signalExitCode("SIGTERM"), 143);
  assert.equal(P.signalExitCode("SIGINT"), 130);
});

test("waitIdle waits for a streaming session", async () => {
  const s = { isStreaming: true };
  setTimeout(() => { s.isStreaming = false; }, 50);
  const t0 = Date.now();
  await P.waitIdle(s, { pollMs: 5 });
  assert.ok(Date.now() - t0 >= 40);
  let called = false;
  await P.waitIdle({ waitForIdle: async () => { called = true; } });
  assert.ok(called);
});

test("survival: package-only stacks survive, own frames die", () => {
  const ext = (f) => { const e = new Error("x"); e.stack = `Error: x\n    at f (${f}:1:1)`; return e; };
  assert.ok(P.isThirdPartyFailure(ext("/a/node_modules/foo/index.js")));
  assert.ok(!P.isThirdPartyFailure(ext(path.join(P.ADAPTER_DIR, "host.mjs"))));
  assert.ok(!P.isThirdPartyFailure(new Error("no frames").message));
  const ev = {}; const target = { on: (k, fn) => { ev[k] = fn; } };
  const died = []; P.installSurvivalHandlers(() => {}, (c) => died.push(c), target);
  ev.uncaughtException(ext("/a/node_modules/foo/index.js"));
  assert.deepEqual(died, []);
  ev.unhandledRejection(ext(path.join(P.ADAPTER_DIR, "host.mjs")));
  assert.deepEqual(died, [1]);
});

test("guardPackageExit passes the host's own exits through", () => {
  const calls = []; const target = { exit: (c) => { calls.push(c); } };
  const restore = P.guardPackageExit(() => {}, target);
  target.exit(3);
  assert.deepEqual(calls, [3]);
  restore();
});

test("host.mjs: SIGTERM exits 143, not 0", async () => {
  const { spawn } = await import("node:child_process");
  const net = await import("node:net");
  const sock = path.join(tmp, "edge.sock");
  const srv = net.createServer((c) => c.on("error", () => {})).listen(sock);
  await new Promise((r) => srv.on("listening", r));
  const host = path.join(P.ADAPTER_DIR, "host.mjs");
  const p = spawn(process.execPath, [host, "--session-id", "s1", "--sock", sock, "--backend", "fake"], { stdio: ["ignore", "ignore", "pipe"] });
  let err = ""; p.stderr.on("data", (d) => { err += d; });
  await new Promise((r) => setTimeout(r, 400));
  p.kill("SIGTERM");
  const code = await new Promise((r) => { if (p.exitCode !== null) r(p.exitCode); else p.on("exit", (c) => r(c)); });
  srv.close();
  assert.equal(code, 143, err);
});
