// Topic open: what `pjcode` (bin/pjcode -> bin/polianka -> bin/polianka-node -> cli.sock "open" ->
// Polianka.CLI.Open on the topic node, or the hub's `topic open` for a hub-homed topic) does in every state the topic,
// its node and the hub can be in.
//
// Actors:
//   clients (NCL pjcode runs): route by the registry (index.json: slug + folder, else the only entry of that slug),
//     else ask the hub; start the node (flock, spawn, wait for the socket); attach (holder); send "open".
//   topic nodes: down -> starting -> loading (topic tables restoring) -> ready -> closing -> stopping -> down.
//     A node resolves the open against its sessions (manager rows) and, when it has no id of its own to go by, the
//     topic's name from its tables (which is not there while loading: the 03:35Z bug).
//   hub: up/down, its topic tables may still be loading (HUB_LOADING).
// Topic states: manager running / paused (close_topic) / complete / killed / released / none yet (just registered),
//   node-homed or hub-homed, renamed (the manager row's slug is the old name), several topics in a folder, the same
//   name in another folder.
//
// One model, many designs: run_topic_open.py rewrites the flag block. "proposed" = every guard on; no_* = one off;
// "today" = the code before this change. A run has a chaos phase (clock < T1: any step, closes, hub flaps) then a
// fault-free drain (a fixed fair schedule); liveness is checked at clock >= T2.
module topic_open {
  // ===== design flags (rewritten by run_topic_open.py) =====
  pure val OWN_TOPIC = true        // a topic node resolves its own topic id (Boot.config id), not by name
  pure val NAME_WAIT = true        // a name lookup while tables load waits (bounded) and says "busy", never "none"
  pure val CLOSING_RETRY = true    // a node that is closing/stopping answers open with "retry", never attaches
  pure val LAUNCHER_RETRY = true   // polianka-node retries (bounded) on retry / no answer / node stopping
  pure val CREATE_LOCK = true      // polianka-node create: registry check + register under create.lock
  pure val CREATE_SERIAL = true    // node create: check + create in one step; an existing own row attaches
  pure val FINISHED_ANSWER = true  // a topic whose manager is complete/killed/released gets an actionable answer
  // ===== scenario (rewritten by run_topic_open.py) =====
  pure val EXISTS = true           // topic 0 ("polianka", folder 0) exists
  pure val HOME = "node"           // where topic 0 lives: "node" or "hub"
  pure val MGR0 = "paused"         // its manager: running / paused / complete / killed / released
  pure val RENAMED = true          // its manager row's slug is an old name (slug match fails, name needed)
  pure val NODE0 = "down"          // its node at the start: down / starting / loading / ready / closing / stopping
  pure val SEVERAL = false         // a second topic ("notes") in the same folder
  pure val OTHER = false           // a topic named "polianka" in folder 1 too
  pure val FROM_OTHER = false      // client 2 runs from folder 1
  pure val NONAME = false          // client 1 opens with no name
  pure val CLOSES = false          // close_topic / holder_gone may close a ready node during chaos
  pure val HUB_FLAKY = false       // the hub may go down and up during chaos
  pure val HUB_DOWN = false        // the hub is down the whole run
  pure val HUB_LOADING = false     // the hub's topic tables are still loading at the start
  pure val LOADK = 3               // ticks a node needs to load its topic tables
  pure val EXPECT_ATTACH = true    // every client should end attached (else: a clear answer is enough)
  pure val NCL = 2
  pure val STARTK = 2
  pure val WMAX = 20               // bounded wait (ticks) for a node to come up / a table / the hub
  pure val TRIES = 4
  pure val T1 = 16
  pure val T2 = 80

  pure val LIVE = Set("running", "paused")
  pure val FIN = Set("complete", "killed", "released")
  pure val GOOD = Set("attached", "retry", "actionable")
  pure val ANSWERS = Set("loading", "ready", "closing")      // states in which cli.sock answers
  pure val MOVING = Set("starting", "loading", "closing", "stopping")
  pure val CL = 1.to(NCL)

  type Topic = { name: int, folder: int, home: str, mgr: str, mgrN: int, mslug: int, node: str, left: int,
                 holders: int }
  // out: "" pending, attached, retry, actionable (clear answers), createErr, noanswer, dying (bad answers)
  type Cl = { pc: str, want: int, from: int, t: int, since: int, tries: int, held: bool, out: str }
  type St = { clock: int, topics: List[Topic], hubUp: bool, hubReady: bool, cl: int -> Cl, misclass: bool,
              closes: int, flaps: int }

  // names: 1 = "polianka", 2 = "notes", 9 = the old name a renamed topic's manager row still carries
  pure def topic(name: int, folder: int, home: str, mgr: str, mslug: int, node: str): Topic =
    { name: name, folder: folder, home: home, mgr: mgr, mgrN: if (mgr == "none") 0 else 1, mslug: mslug, node: node,
      left: if (node == "starting") STARTK else if (node == "loading") LOADK else 0, holders: 0 }

  pure val T0: List[Topic] =
    (if (EXISTS) List(topic(1, 0, HOME, MGR0, if (RENAMED) 9 else 1, if (HOME == "node") NODE0 else "na")) else List())
      .concat(if (SEVERAL) List(topic(2, 0, "node", "paused", 2, "down")) else List())
      .concat(if (OTHER) List(topic(1, 1, "node", "paused", 1, "down")) else List())

  pure def one(S: Set[int]): int = S.fold(-1, (a, b) => if (b > a) b else a)
  pure def least(S: Set[int]): int = S.fold(1000, (a, b) => if (b < a) b else a)

  // the route rule of polianka-index (and of the hub's find): the topic of that name in this folder, else the only
  // topic of that name anywhere
  pure def pick(x: St, want: int, from: int, home: str): Set[int] =
    val byName = x.topics.indices().filter(k => x.topics[k].name == want and x.topics[k].home == home)
    val here = byName.filter(k => x.topics[k].folder == from)
    if (here.size() > 0) here else if (byName.size() == 1) byName else Set()

  pure def setc(x: St, i: int, c: Cl): St =
    val old = x.cl.get(i)
    { ...x, cl: x.cl.set(i, if (c.pc != old.pc) { ...c, since: -1 } else c) }
  pure def sett(x: St, t: int, tp: Topic): St = { ...x, topics: x.topics.replaceAt(t, tp) }

  // the last holder leaving a ready node closes it (cli_socket finish(:close))
  pure def dropHolder(x: St, t: int): St =
    val tp = x.topics[t]
    val h = if (tp.holders > 0) tp.holders - 1 else 0
    sett(x, t, { ...tp, holders: h, node: if (h == 0 and tp.node == "ready") "closing" else tp.node })

  pure def finish(x: St, i: int, out: str): St =
    val c = x.cl.get(i)
    val keep = out == "attached" or out == "dying"
    val x1 = if (c.held and not(keep)) dropHolder(x, c.t) else x
    setc(x1, i, { ...c, pc: "done", out: out, held: c.held and keep })

  // bounded wait: start the clock, give a retryable answer when it runs out
  pure def wait(x: St, i: int): St =
    val c = x.cl.get(i)
    if (c.since >= 0 and x.clock - c.since >= WMAX) { if (c.pc == "hub") finish(x, i, "retry") else retryOr(x, i, "retry") }
    else setc(x, i, { ...c, since: if (c.since < 0) x.clock else c.since })

  pure def retryOr(x: St, i: int, out: str): St =
    val c = x.cl.get(i)
    if (LAUNCHER_RETRY and c.tries < TRIES) {
      val x1 = if (c.held) dropHolder(x, c.t) else x
      setc(x1, i, { ...c, pc: "start", tries: c.tries + 1, held: false, since: -1 })   // each try has its own wait
    } else finish(x, i, out)

  pure def newTopic(x: St, i: int): St =
    val c = x.cl.get(i)
    setc({ ...x, topics: x.topics.append(topic(c.want, c.from, "node", "none", c.want, "down")) }, i,
         { ...c, pc: "start", t: x.topics.length() })

  pure def attachTo(x: St, i: int): St =
    val c = x.cl.get(i)
    finish(sett(x, c.t, { ...x.topics[c.t], mgr: "running" }), i, "attached")

  // OpenApi.create on the node
  pure def nodeCreate(x: St, i: int): St =
    val c = x.cl.get(i)
    val tp = x.topics[c.t]
    if (CREATE_SERIAL) {
      if (LIVE.contains(tp.mgr)) attachTo(x, i)
      else if (FIN.contains(tp.mgr)) finish(x, i, "actionable")
      else finish(sett(x, c.t, { ...tp, mgr: "running", mgrN: tp.mgrN + 1 }), i, "attached")
    } else if (tp.mgrN > 0) finish(x, i, "createErr")   // "this topic node already holds topic ..."
    else setc(x, i, { ...c, pc: "ncreate" })

  pure def cstep(x: St, i: int): St =
    val c = x.cl.get(i)
    val tp = if (c.t >= 0 and c.t < x.topics.length()) x.topics[c.t] else topic(0, 0, "na", "none", 0, "na")
    if (c.pc == "route") {
      if (c.want == 0) {
        val f = x.topics.indices().filter(k => x.topics[k].folder == c.from)
        if (f.size() == 1) setc(x, i, { ...c, want: x.topics[one(f)].name })
        else finish(x, i, "actionable")      // no topic here / several here: name one
      } else {
        val r = pick(x, c.want, c.from, "node")
        if (r.size() == 1) setc(x, i, { ...c, pc: "start", t: one(r) }) else setc(x, i, { ...c, pc: "hub" })
      }
    } else if (c.pc == "hub") {
      if (not(x.hubUp)) { if (LAUNCHER_RETRY) wait(x, i) else finish(x, i, "retry") }   // "hub unreachable"
      else {
        val h = pick(x, c.want, c.from, "hub")
        if (h.size() == 0) setc(x, i, { ...c, pc: "create" })            // owner answer "none"
        else {
          val t = one(h)
          val ht = x.topics[t]
          val c1 = { ...c, t: t }
          val x1 = setc(x, i, c1)
          if (not(x.hubReady) and ht.mslug != c.want) {
            if (NAME_WAIT) wait(x1, i) else setc({ ...x1, misclass: true }, i, { ...c1, pc: "create" })
          } else if (FIN.contains(ht.mgr)) {
            if (FINISHED_ANSWER) finish(x1, i, "actionable") else setc({ ...x1, misclass: true }, i, { ...c1, pc: "create" })
          } else attachTo(x1, i)
        }
      }
    } else if (c.pc == "create") {
      // create.lock dedups by slug + folder against the registry
      val r = x.topics.indices().filter(k => x.topics[k].home == "node" and x.topics[k].name == c.want
                                             and x.topics[k].folder == c.from)
      if (r.size() > 0) setc(x, i, { ...c, pc: "start", t: one(r) })
      else if (CREATE_LOCK) newTopic(x, i)
      else setc(x, i, { ...c, pc: "create2" })
    } else if (c.pc == "create2") newTopic(x, i)
    else if (c.pc == "start") {
      if (tp.node == "down") setc(sett(x, c.t, { ...tp, node: "starting", left: STARTK }), i,
                                  { ...c, since: if (c.since < 0) x.clock else c.since })
      else if (tp.node == "starting") wait(x, i)
      // polianka-node: after a "closing" answer (or a node that is stopping) wait until the old node is gone
      else if (tp.node == "stopping" or (tp.node == "closing" and c.tries > 0)) {
        if (LAUNCHER_RETRY) wait(x, i) else finish(x, i, "noanswer")
      }
      else setc(x, i, { ...c, pc: "attach" })
    } else if (c.pc == "attach") {
      if (ANSWERS.contains(tp.node)) setc(sett(x, c.t, { ...tp, holders: tp.holders + 1 }), i, { ...c, pc: "open", held: true })
      else retryOr(x, i, "noanswer")
    } else if (c.pc == "open") {
      if (not(ANSWERS.contains(tp.node))) retryOr(x, i, "noanswer")
      else if (tp.node == "closing") { if (CLOSING_RETRY) retryOr(x, i, "retry") else finish(x, i, "dying") }
      else {
        val seen = OWN_TOPIC or tp.node == "ready" or tp.mslug == c.want
        if (not(seen)) { if (NAME_WAIT) wait(x, i) else nodeCreate({ ...x, misclass: x.misclass or tp.mgrN > 0 }, i) }
        else if (LIVE.contains(tp.mgr)) attachTo(x, i)
        else if (FIN.contains(tp.mgr)) { if (FINISHED_ANSWER) finish(x, i, "actionable") else nodeCreate({ ...x, misclass: true }, i) }
        else nodeCreate(x, i)     // just registered: no manager yet
      }
    } else if (c.pc == "ncreate") finish(sett(x, c.t, { ...tp, mgr: "running", mgrN: tp.mgrN + 1 }), i, "attached")
    else x

  pure def envStep(x: St, t: int): St =
    val tp = x.topics[t]
    if (tp.node == "starting") sett(x, t, if (tp.left > 1) { ...tp, left: tp.left - 1 } else { ...tp, node: "loading", left: LOADK })
    else if (tp.node == "loading") sett(x, t, if (tp.left > 1) { ...tp, left: tp.left - 1 } else { ...tp, node: "ready", left: 0 })
    else if (tp.node == "closing") sett(x, t, { ...tp, node: "stopping", mgr: if (tp.mgr == "running") "paused" else tp.mgr })
    else if (tp.node == "stopping") sett(x, t, { ...tp, node: "down", holders: 0 })
    else x

  pure def isDue(x: St, i: int): bool =
    val c = x.cl.get(i)
    c.pc != "done" and c.since >= 0 and x.clock - c.since >= WMAX

  var s: St

  action init = s' = {
    clock: 0, topics: T0, hubUp: not(HUB_DOWN), hubReady: not(HUB_LOADING), misclass: false, closes: 0, flaps: 0,
    cl: CL.mapBy(i => { pc: "route", want: if (i == 1 and NONAME) 0 else 1, from: if (i == 2 and FROM_OTHER) 1 else 0,
                        t: -1, since: -1, tries: 0, held: false, out: "" })
  }

  action go(nx: St): bool = s' = { ...nx, clock: s.clock + 1 }

  action chaos = any {
    all { CL.exists(i => cstep(s, i) != s), nondet i = CL.filter(i => cstep(s, i) != s).oneOf() go(cstep(s, i)) },
    all { s.topics.indices().exists(t => MOVING.contains(s.topics[t].node)),
          nondet t = s.topics.indices().filter(t => MOVING.contains(s.topics[t].node)).oneOf() go(envStep(s, t)) },
    all { HUB_LOADING, not(s.hubReady), go({ ...s, hubReady: true }) },
    all { HUB_FLAKY, s.flaps < 2, go({ ...s, hubUp: not(s.hubUp), flaps: s.flaps + 1 }) },
    // close_topic (or holder_gone) on a ready node
    all { CLOSES, s.closes < 2, s.topics.indices().exists(t => s.topics[t].node == "ready"),
          nondet t = s.topics.indices().filter(t => s.topics[t].node == "ready").oneOf()
          go({ ...sett(s, t, { ...s.topics[t], node: "closing" }), closes: s.closes + 1 }) },
    go(s),
  }

  action drain =
    val due = CL.filter(i => isDue(s, i))
    val moving = s.topics.indices().filter(t => MOVING.contains(s.topics[t].node))
    val act = CL.filter(i => cstep(s, i) != s)
    if (due.size() > 0) go(cstep(s, least(due)))
    else if (not(s.hubUp) and not(HUB_DOWN)) go({ ...s, hubUp: true })
    else if (HUB_LOADING and not(s.hubReady)) go({ ...s, hubReady: true })
    else if (act.size() > 0) go(cstep(s, least(act)))      // clients first: a client never starves behind a long load
    else if (moving.size() > 0) go(envStep(s, least(moving)))
    else go(s)

  action step = if (s.clock < T1) chaos else drain

  // ---------------- properties ----------------
  val after = s.clock >= T2
  // safety, every state
  val NoCreateError = CL.forall(i => s.cl.get(i).out != "createErr")          // the 03:35Z message
  val NoSecondManager = s.topics.indices().forall(t => s.topics[t].mgrN <= 1)
  val OneNamePerFolder = s.topics.indices().forall(a => s.topics.indices().forall(b =>
    a >= b or s.topics[a].name != s.topics[b].name or s.topics[a].folder != s.topics[b].folder))
  val NoMisclassify = not(s.misclass)     // no resolver answered "none"/create for a topic that exists
  val NoAttachToClosing = CL.forall(i => s.cl.get(i).out != "dying")
  val WaitBounded = CL.forall(i => s.cl.get(i).since < 0 or s.clock - s.cl.get(i).since <= WMAX + NCL)
  // liveness, after the drain
  val AllAnswered = not(after) or CL.forall(i => GOOD.contains(s.cl.get(i).out))
  val ExistingAttaches = not(after) or not(EXPECT_ATTACH) or CL.forall(i => s.cl.get(i).out == "attached")
}
