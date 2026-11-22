// Golden fixture generator: runs the TS reference (polianka/ext) on the inputs in this dir and writes expected_*.json.
//   TZ=UTC node --experimental-strip-types test/root/fixtures/gen.ts [path/to/polianka/ext/src]
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";
import { syncBuiltinESMExports } from "node:module";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SRC = process.argv[2] ?? path.resolve(HERE, "../../../../polianka/ext/src");
const imp = (p: string) => import(path.join(SRC, p));

const realRead = fs.readFileSync;
let fakeFiles: Record<string, string> = {};
(fs as any).default.readFileSync = function (p: any, ...rest: any[]) {
  if (typeof p === "string" && p in fakeFiles) return fakeFiles[p];
  if (typeof p === "string" && p.startsWith("/work/repo/")) { const e: any = new Error("ENOENT"); e.code = "ENOENT"; throw e; }
  return (realRead as any)(p, ...rest);
};
syncBuiltinESMExports();

const { PromptRuntime } = await imp("runtime/promptsrt.ts");
const { loadLibrary } = await imp("prompts/node.ts");
const { Ledger, foldLines } = await imp("ledger/ledger.ts");
const { digestText, ManagerQueue } = await imp("runtime/mgrqueue.ts");
const { waitingWhy, saysWaiting } = await imp("runtime/settle.ts");
const { outstandingWork, inProcessWork } = await imp("runtime/outstanding.ts");
const { idleGate, ReleaseWatch, relaunchOutcome, releaseIdOf } = await imp("runtime/stale.ts");
const { Obligations, ageText } = await imp("runtime/obligations.ts");
const { WakeBudget } = await imp("runtime/wakes.ts");

const realNow = Date.now;
const setNow = (ms: number) => { Date.now = () => ms; };

// ------------------------------------------------------------------ compose
function fakeRt(st: any) {
  const recs = new Map<string, any>(st.children.map((s: any) => [s.id, { s }]));
  const ledger = Object.create(Ledger.prototype);
  ledger.entries = foldLines(st.ledger_lines);
  const rt: any = {
    repo: st.repo, rootSid: st.root_sid, topic: st.topic, dirKey: st.dir_key, extVersion: st.ext_version,
    rootModel: () => st.root_model, rootThinking: () => st.root_thinking, exploreOn: () => st.explore, modelsLine: () => st.models_line,
    pres: { st: { forced: st.presence.forced }, present: () => st.presence.present },
    autonomyFor: (sid: string) => st.autonomy[sid],
    children: { get: (sid: string) => recs.get(sid), effectiveOf: (rec: any) => rec.s.effective ?? null },
    actionsRt: { promptSection: (sid: string) => st.actions[sid] ?? null },
    tv: { list: () => st.tv },
    ledger,
    nodeName: (sid: string) => recs.get(sid)?.s.name ?? sid,
  };
  rt.nodeInfo = function (sid: string) {
    if (sid === rt.rootSid) return { id: sid, ancestors: [], isRoot: true, mode: null };
    const anc: string[] = []; let cur = recs.get(sid);
    for (let i = 0; cur && i < 20; i++) { const p = cur.s.parent ?? rt.rootSid; anc.push(p); cur = recs.get(p); }
    return { id: sid, ancestors: anc, isRoot: false, mode: recs.get(sid)?.s.mode ?? null };
  };
  rt.cardFor = function (sid: string) {
    const label = sid === rt.rootSid ? `topic ${rt.topic.name}` : `session ${rt.nodeName(sid)} of topic ${rt.topic.name}`;
    const budget = Number(rt.topic.settings?.ledger?.task_card_budget ?? 1500);
    return ledger.card(rt.nodeInfo(sid), label, budget);
  };
  return rt;
}

function runCompose() {
  const inp = JSON.parse(realRead(path.join(HERE, "input_compose.json"), "utf8") as string);
  const out: any[] = [];
  for (const c of inp.compose_cases) {
    const st = c.state;
    setNow(st.now);
    fakeFiles = Object.fromEntries(Object.entries(st.tasks).map(([k, v]) => [path.join(st.repo, k), v]));
    const rt = fakeRt(st);
    const pr = new PromptRuntime(rt);
    pr.lib = loadLibrary({ repo: st.folder ? path.join(HERE, "folder_repo") : null, shippedDir: path.join(HERE, "prompts") });
    for (const sid of [st.root_sid, ...st.children.map((s: any) => s.id)]) {
      let r: any;
      try {
        const c2 = pr.composeFor(sid);
        const { composed_at, ...rec } = c2.record;
        const card = rt.cardFor(sid);
        r = { sections: c2.sections, record: rec, warnings: c2.warnings, card_hash: card.hash, card_ids: card.ids, card_omitted: card.omitted };
      } catch (e: any) { r = { error: e.code ?? String(e) }; }
      out.push({ case: c.name, sid, ...r });
    }
  }
  return out;
}

// ------------------------------------------------------------------ small pure functions
function runPure() {
  const inp = JSON.parse(realRead(path.join(HERE, "input_pure.json"), "utf8") as string);
  return {
    digest: inp.digest.map((items: any) => digestText(items)),
    says_waiting: inp.says_waiting.map((t: any) => saysWaiting(t)),
    waiting_why: inp.waiting_why.map((s: any) => waitingWhy(s)),
    outstanding: inp.outstanding.map((f: any) => ({ ...outstandingWork(f), in_process: inProcessWork(f) })),
    idle_gate: inp.idle_gate.map((v: any) => idleGate(v)),
    age_text: inp.age_text.map((s: number) => ageText(s)),
    relaunch_outcome: inp.relaunch_outcome.map(([p, m]: any) => relaunchOutcome(p, m)),
    release_id: inp.release_id.map((p: string) => releaseIdOf(p)),
    release_watch: inp.release_watch.map((sc: any) => {
      let now = 0, live: any = null, idle: any = { idle: true, why: null };
      const state = { attempts: { ...(sc.attempts ?? {}) } };
      const relaunched: string[] = [];
      const w = new ReleaseWatch({ now: () => now, mine: sc.mine, live: () => live, autoRelaunch: () => sc.auto !== false, gate: () => idle, state, save() {}, relaunch: (s: string) => relaunched.push(s), settleMs: sc.settle_ms });
      return sc.ticks.map((t: any) => { now = t.now; live = t.live; idle = t.gate ?? { idle: true, why: null }; const d = w.tick(); return { d, stale: w.isStale(), stale_for: w.staleForMs(), attempts: JSON.parse(JSON.stringify(state.attempts)) }; });
    }),
  };
}

// ------------------------------------------------------------------ obligations, wakes, queue
function runStateful() {
  const inp = JSON.parse(realRead(path.join(HERE, "input_stateful.json"), "utf8") as string);
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "pk-gen-"));
  const obl = inp.obligations.map((sc: any) => {
    const recs = new Map<string, any>(sc.children.map((c: any) => [c.s.id, c]));
    const rt: any = {
      rtDir: tmp, rootSid: sc.root_sid, log() {}, asks: { open: () => sc.asks }, actionsRt: { queued: sc.actions_queued },
      children: { recs, get: (id: string) => recs.get(id), byNameOrId: (t: string) => recs.get(t) ?? [...recs.values()].find((r) => r.s.name === t) },
      nodeName: (sid: string) => recs.get(sid)?.s.name ?? sid,
    };
    try { fs.rmSync(path.join(tmp, "obligations.json")); } catch { /* none */ }
    const o = new Obligations(rt);
    o.st = JSON.parse(JSON.stringify(sc.store));
    const now = sc.now;
    setNow(now);
    return {
      list: o.list(now), lines_all: o.lines(null, now), lines_for: Object.fromEntries(sc.lines_for.map((s: string) => [s, o.lines(s, now)])),
      for_session: Object.fromEntries(sc.lines_for.map((s: string) => [s, o.forSession(s, now)])),
      overdue: o.takeOverdue(now).map((x: any) => x.id), overdue_again: o.takeOverdue(now).map((x: any) => x.id), nudged_keys: Object.keys(o.st.nudged).sort(),
    };
  });
  const wakes = inp.wakes.map((sc: any) => {
    const logs: string[] = [];
    const wb = new WakeBudget(null, (m: string) => logs.push(m));
    (wb as any).recs = JSON.parse(JSON.stringify(sc.recs));
    const counts = sc.record.map((r: any) => wb.record(r.source, r.detail, r.now));
    return { counts, logs, recs: (wb as any).recs, by_source: wb.bySource(sc.query_now), count: wb.count(sc.query_now) };
  });
  const queue = inp.queue.map((sc: any) => {
    let now = sc.start, ready = true;
    const sent: any[] = [];
    let failNext = false;
    const q = new ManagerQueue({ file: null, groupWaitMs: sc.group_wait_ms, redeliverMs: sc.redeliver_ms, ready: () => ready, now: () => now,
      send: (b: any) => { if (failNext) { failNext = false; throw new Error("boom"); } sent.push(b); } });
    q.start();
    const trace = sc.ops.map((op: any) => {
      if (op.now != null) now = op.now;
      if (op.ready != null) ready = op.ready;
      let r: any = null;
      switch (op.op) {
        case "add": q.add(op.item); break;
        case "drop": r = q.drop(op.key); break;
        case "flush": if (op.fail) failNext = true; r = q.flush(!!op.force); break;
        case "confirm": r = q.confirm(op.batch != null ? sent[op.batch]?.id : "nope"); break;
        case "sweep": q.sweep(); break;
        case "tick": break;
      }
      return { r, pending: q.pendingItems().map((i: any) => i.key), inflight: q.inflightCount(), sent: sent.map((b) => b.items.map((i: any) => i.key)) };
    });
    q.stop();
    return trace;
  });
  fs.rmSync(tmp, { recursive: true, force: true });
  return { obligations: obl, wakes, queue };
}

const write = (n: string, v: unknown) => fs.writeFileSync(path.join(HERE, n), JSON.stringify(v, null, 1) + "\n");
write("expected_compose.json", runCompose());
if (fs.existsSync(path.join(HERE, "input_pure.json"))) write("expected_pure.json", runPure());
if (fs.existsSync(path.join(HERE, "input_stateful.json"))) write("expected_stateful.json", runStateful());
Date.now = realNow;
