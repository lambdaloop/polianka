// Records and reconcilers: the whole hub / topic node / machine design as stored records and owner loops.
//
// Three stores, each with one writer per record half:
//   hub store     (hub):          hOut = records the hub holds for the home machine (web sends, web card answers,
//                                 wanted config, wanted release, grants, close, request outcomes); hCopy = a derived,
//                                 throw-away copy of the topic log; the hub's own policy state (request outcomes).
//   topic store   (topic node):   log = the topic's events and request records (messages, turns, cards, lands,
//                                 manager requests, wakes, claims); cursors; wanted config; taken marks; TUI memo.
//   machine store (machine agent): pulled wanted release and grants, install step, start expectation, quarantine.
// Volatile: session process state, hints, the page's live subscription, pushes (in ablations).
// Everything moves by pull: a reader asks for "records after my cursor" on a hint or on a timer and stores the cursor
// with what it applied, in one local transaction. Hints carry no data and may be lost.
//
// One model, many designs: tools/run_recs.py rewrites the flag block. "proposed" = every rule on; no_* = one rule off.
// Issue tags I1..I11 refer to the 11 issues of Dec 4-7 (see ../issues.md); each is a fault or a property below.
// A run has a chaos phase (clock < T1: user work, faults, any step) then a fault-free drain (a fixed fair schedule);
// liveness properties are checked at clock >= T2.
module recs {
  // ===== design flags (rewritten by tools/run_recs.py) =====
  pure val ONE_WRITER = true      // rule 1: only the owner writes its records (no hub-local rows, one land runner)
  pure val VERSIONED_SEEN = true  // rule 2: a session runs a turn only when seen config names the wanted version
  pure val SEEN_ON_FAIL = true    // rule 3: a failed attempt still writes its outcome (with the reason)
  pure val EXPECT = true          // rule 5: the agent remembers a start it made until the process shows up
  pure val QUARANTINE = true      // rule 9: after QMAX failed starts the seen record says quarantined, starts stop
  pure val REQ_FIRST = true       // rules 7 and 10: the request record / step is stored before the effect, and the
                                  //   resumed step checks the actual state before redoing the effect
  pure val ENDING_STATE = true    // rule 8: closing is a stored "ending" state the owner finishes (tombstone)
  pure val PULL_TIMER = true      // readers also pull on a timer (hints are optional)
  pure val STATIC = true          // the machine store is durable: the machine keeps the last wanted it pulled
  pure val COPY_CHECK = true      // the hub compares its copy with the home (count + hash) and rebuilds on mismatch
  pure val REQ_RECORDS = true     // requests are stored records; false = calls refused while the target is not ready
  pure val WAKE_RECORD = true     // a wake is a record the reader takes by cursor; false = a volatile push
  pure val SEND_RECORD = true     // a web send is stored by the hub at once ("queued"); false = 2 s call to the node
  pure val CURSOR_CHECK = true    // a pull reply is applied only at the reader's cursor (drop, dup, reorder are harmless)
  pure val HUB_DURABLE = true     // the hub store is on disk before the page says "queued"
  pure val GRANT_AT_CALL = true   // every tool call checks the machine store's current grant (not a copy from turn start)
  pure val HANDOFF_WAIT = true    // a new home starts sessions only after the old home's seen record says released
  pure val WATCH_RULES = true     // c11: a watch's outcome comes from the job's state and its whole output, checked by
                                  //   the topic's home; a job that ended or passed its deadline always wakes the owner
  pure val NODE_PAGES = true      // c15: the topic's home serves the page (reads its own records, takes sends when the hub
                                  //   is down); the hub only routes and keeps the cross-topic index
  pure val DECLARED = true        // the topic declares its release actions; the manager's request within it needs no card
  pure val BUG_MANAGER_ANY = false // (mutation) manager authority also covers undeclared commands
  pure val BUG_PARENT_FIRST = false // (mutation) closing stops the parent session before its child
  // ===== scenario flags =====
  pure val LILI_AWAY = false      // Lili answers nothing (cards stay open)
  pure val HUB_GONE = false       // the hub is down for the whole run (the machine runs on what it pulled before)
  pure val CLOSE = false          // Lili closes the topic during the run
  pure val BAD_BUILD = false      // release 2 cannot start sessions (a launch failure, exit 7 style)
  pure val TASK_DIES = false      // the background task's process dies and the watched job hangs before they finish
  pure val MOVE = false           // Lili moves the topic to another machine (B) during the run
  pure val CRASH_POINTS = false   // the drain crashes once at each half-done point (after an effect, before its record)
  pure val FAULTS = Set("node_restart", "agent_restart", "relaunch", "hub_restart", "hub_down", "flap", "hint_drop",
                        "spawn_lost", "copy_loss", "catalog", "lapse", "pubsub", "conflict", "tui_restart",
                        "reader_crash", "cache_loss", "drop", "dup", "hub_lose", "task_kill", "watch_broken", "job_hang")
  pure val MAXFAULT = 2
  // ===== end flags =====

  pure val MSGS = Set(1, 2)     // web sends (ids 1, 2); TUI message id 3
  pure val TID = 3
  pure val LANDS = Set(1)
  pure val REQS = Set(21, 22, 23)   // manager requests: 21 reload (declared release action), 22 adhoc (undeclared), 23 prune (declared, runs on the node)
  pure val SID = 4                   // the message a schedule delivers
  pure val ALLM = MSGS.union(Set(TID, SID))
  pure val QMAX = 2
  pure val BOOTK = 2
  pure val BADREL = 2
  pure val T1 = 30
  pure val T2 = 240

  type Row = { k: str, id: int, v: int }
  type St = {
    clock: int, faults: int,
    hubUp: bool, linkUp: bool, hintN: bool, hintA: bool, hintH: bool,
    // hub store
    hOut: List[Row], hCopy: List[Row], relWanted: int, cfgHub: int, grants: List[int],
    hubDone: Set[int], hubCard: Set[int], hubAnswered: bool, hubLive: Set[int], closedAsked: bool,
    // hub cache and page
    cacheOk: bool, wState: int -> str, draft: int -> bool, shownN: int, dispSub: bool, dotShown: bool,
    // topic store
    log: List[Row], nCur: int, cfgWant: int, taken: Set[int], tuiMemo: Set[int], ending: bool, closed: bool,
    landSt: int -> str, mgrReq: int -> str, mgrAtt: int -> int, mgrKnows: Set[int], claims: int,
    // node and session runtime (volatile)
    bootLeft: int, nodeRel: int, daemons: int, starting: int, busy: bool, memTake: int,
    cfgSeen: int, ready: bool, tuiOn: bool, tuiReq: Set[int], tuiReply: Set[int], tuiOk: Set[int],
    wakeQ: Set[int], wakeHeld: Set[int],
    // wire: pull replies in flight (reader, index); may be dropped, duplicated, delivered in any order
    wire: List[(str, int)],
    // TUI transcript view (a cursor into the topic log), child session, tool calls, task, schedule, prune
    tuiShown: int, child: bool, childWant: bool, parentStopFirst: int, turnGrant: int, calledAt: int, badWrites: int, staleDenies: int,
    taskSt: str, schedSt: str, memFired: bool, pruneSt: str, pruned: bool, memPrune: bool, pruneRuns: int,
    // topic move: wanted home (1 = A, 2 = B), B's agent and session
    homeWant: int, aHome: int, bKnowsHome: bool, bDaemons: int, released: bool, maxHomes: int, copyHurt: bool, crashed: Set[str],
    // a watched job: none, running, ended, hung; its real outcome; the agent's hand check broken; the watch's verdict
    jobSt: str, jobOut: str, watchBroken: bool, watchSaid: str,
    // machine store
    aCur: int, relWant: int, installed: int, relSeen: int, actStep: str, memStep: bool, expect: bool,
    failStarts: int, quarantined: bool, gVer: int, gVal: int, knows: bool, memLive: Set[int], merged: Set[int],
    conflict: Set[int],
    // effects and bad-event counters
    modelGot: int -> int, installs: int -> int, merges: int -> int, adhocRuns: int,
    wrongTurns: int, kills: int, noRoute: int, unauth: int, liliDeclared: int, lapses: int,
    refused: Set[int], maxDaemons: int, badStarts: int
  }

  // ---------------- helpers ----------------
  pure def hasR(l: List[Row], k: str, id: int): bool = l.indices().exists(i => l[i].k == k and l[i].id == id)
  pure def hasK(l: List[Row], k: str): bool = l.indices().exists(i => l[i].k == k)
  pure def cnt(l: List[Row], k: str, id: int): int = l.foldl(0, (a, r) => if (r.k == k and r.id == id) a + 1 else a)
  pure def rowKeys(l: List[Row]): Set[(str, int)] = l.foldl(Set(), (a, r) => a.union(Set((r.k, r.id))))
  pure def noDupRows(l: List[Row]): bool = l.indices().forall(i => l.indices().forall(j => i == j or l[i] != l[j]))
  pure def isPrefix(a: List[Row], b: List[Row]): bool = a.length() <= b.length() and a.indices().forall(i => a[i] == b[i])
  pure def removeAt(l: List[Row], i: int): List[Row] = l.slice(0, i).concat(l.slice(i + 1, l.length()))
  pure def rec(k: str, id: int, v: int): Row = { k: k, id: id, v: v }

  // the owner appends to its log (the hub hears a hint)
  pure def appendLog(x: St, r: Row): St = { ...x, log: x.log.append(r), hintH: true }
  // the hub stores a record for the home machine (node and agent hear a hint)
  pure def pushOut(x: St, r: Row): St = { ...x, hOut: x.hOut.append(r), hintN: true, hintA: true }
  // something worth a wake for the manager: a record in the topic store, or (ablation) a volatile push
  pure def wake(x: St, id: int): St =
    if (WAKE_RECORD) { if (hasR(x.log, "wake", id)) x else appendLog(x, rec("wake", id, 0)) }
    else { ...x, wakeQ: x.wakeQ.union(Set(id)) }
  pure def cutVolatile(x: St): St =
    { ...x, hintN: false, hintA: false, hintH: false, hubLive: Set(), wire: List(),
      wakeQ: if (WAKE_RECORD) x.wakeQ else Set(), wakeHeld: if (WAKE_RECORD) x.wakeHeld else Set() }
  pure def gate(x: St): bool = if (VERSIONED_SEEN) x.cfgSeen == x.cfgWant else x.ready

  // ---------------- hub and page ----------------
  // I2: a web send is stored in the hub store under one id and the page says "queued" at once; the draft is cleared
  // only on that accept. Ablation: the page waits on a 2 s call to the node and says "Not sent" on the cap.
  // (ablation) lost = the node took the message but the reply missed the 2 s cap: the page says "Not sent" anyway
  pure def webSendL(x: St, w: int, lost: bool): St =
    // c15: with the hub gone and no node pages the page cannot reach anything: the send fails
    if (HUB_GONE and not(NODE_PAGES)) { ...x, wState: x.wState.set(w, "failed"), refused: x.refused.union(Set(w)) }
    else if (SEND_RECORD and NODE_PAGES and not(x.hubUp)) { ...appendLog(x, rec("msg", w, 0)), wState: x.wState.set(w, "queued"), draft: x.draft.set(w, false) }
    else if (SEND_RECORD) { ...pushOut(x, rec("msg", w, 0)), wState: x.wState.set(w, "queued"), draft: x.draft.set(w, false) }
    else if (x.linkUp and x.bootLeft == 0 and x.daemons > 0 and not(x.busy) and not(lost))
      { ...appendLog(x, rec("msg", w, 0)), wState: x.wState.set(w, "queued"), draft: x.draft.set(w, false) }
    else if (x.linkUp and x.bootLeft == 0 and x.daemons > 0 and not(x.busy))
      { ...appendLog(x, rec("msg", w, 0)), wState: x.wState.set(w, "failed"), refused: x.refused.union(Set(w)) }
    else { ...x, wState: x.wState.set(w, "failed"), refused: x.refused.union(Set(w)) }
  pure def webSend(x: St, w: int): St = webSendL(x, w, false)
  // I3/I7: the owner catalog cannot be read. With one writer the hub still only stores the send for the home;
  // the ablation writes the row into its own copy (a row the home never has).
  pure def webSendNoOwner(x: St, w: int): St =
    if (ONE_WRITER) webSend(x, w)
    else { ...x, hCopy: x.hCopy.append(rec("msg", w, 9)), wState: x.wState.set(w, "queued"), draft: x.draft.set(w, false) }

  pure def canPullH(x: St): bool = x.hubUp and x.linkUp and x.hCopy.length() < x.log.length() and (x.hintH or PULL_TIMER)
  pure def pullHAt(x: St, i: int): St = { ...x, hCopy: x.hCopy.append(x.log[i]), hintH: i + 1 < x.log.length() }
  pure def pullH(x: St): St = pullHAt(x, x.hCopy.length())
  pure def copyBad(x: St): bool = not(isPrefix(x.hCopy, x.log))
  // I3/I7: count + hash check against the home; a mismatch rebuilds the copy from the home in one fetch
  pure def rebuild(x: St): St = { ...x, hCopy: x.log, copyHurt: false, shownN: if (x.shownN > x.log.length()) x.log.length() else x.shownN }

  // c15: with node pages the page reads the home's own records; else the hub copy
  pure def pageSrc(x: St): List[Row] = if (NODE_PAGES) x.log else x.hCopy
  // I1: the page holds a cursor into the copy; live deltas need a subscription, the timer re-subscribes and pulls
  pure def canDispLive(x: St): bool = x.dispSub and x.cacheOk and x.shownN < pageSrc(x).length()
  pure def canDispPull(x: St): bool = PULL_TIMER and (NODE_PAGES or x.hubUp) and (not(x.dispSub) or not(x.cacheOk) or x.shownN != pageSrc(x).length()
                                       or x.dotShown != x.busy)
  // a pull re-reads the store (a missing cache table is rebuilt from it)
  pure def dispPull(x: St): St = { ...x, dispSub: true, cacheOk: true, shownN: pageSrc(x).length(), dotShown: x.busy }
  // I2/I9: the page status comes from the copy: "delivered" once the session's turn for that message is there
  pure def canWebSee(x: St, w: int): bool = x.wState.get(w) == "queued" and hasR(pageSrc(x), "turn", w)

  // hub policy over pulled request records (rule 1: the hub writes only its own outcome records)
  pure def canPolicy(x: St, r: int): bool = x.hubUp and hasR(x.hCopy, "req", r) and not(x.hubDone.contains(r)) and not(x.hubCard.contains(r))
    and not(hasR(x.hOut, "prune", r))
  // the hub closes the prune request once the node's done record is in its copy
  pure def canPruneClose(x: St): bool = x.hubUp and hasR(x.hCopy, "prunedone", 23) and not(x.hubDone.contains(23))
  pure def pruneClose(x: St): St = pushOut({ ...x, hubDone: x.hubDone.union(Set(23)) }, rec("reqdone", 23, 0))
  pure def release(x: St, r: int): St = {
    val y = pushOut({ ...x, relWanted: x.relWanted + 1 }, rec("rel", 0, x.relWanted + 1))
    pushOut({ ...y, hubDone: y.hubDone.union(Set(r)), hubCard: y.hubCard.exclude(Set(r)) }, rec("reqdone", r, 0))
  }
  pure def policy(x: St, r: int): St =
    if (r == 21 and DECLARED) release(x, r)   // a declared release action: the hub sets wanted release, no card
    else if (r == 23 and DECLARED) pushOut(x, rec("prune", 23, 0))   // declared, runs on the node: routed, no card
    else if (r == 22 and BUG_MANAGER_ANY)
      pushOut({ ...x, adhocRuns: x.adhocRuns + 1, unauth: x.unauth + 1, hubDone: x.hubDone.union(Set(r)) }, rec("reqdone", r, 0))
    else { ...x, hubCard: x.hubCard.union(Set(r)) }   // needs Lili: a card
  pure def canLili(x: St, r: int): bool = not(LILI_AWAY) and x.hubUp and x.hubCard.contains(r)
  pure def lili(x: St, r: int): St =
    if (r == 21) { ...release(x, r), liliDeclared: x.liliDeclared + 1 }
    else if (r == 23) { ...pushOut(x, rec("prune", 23, 0)), hubCard: x.hubCard.exclude(Set(r)), liliDeclared: x.liliDeclared + 1 }
    else pushOut({ ...x, adhocRuns: x.adhocRuns + 1, hubCard: x.hubCard.exclude(Set(r)), hubDone: x.hubDone.union(Set(r)) }, rec("reqdone", r, 0))

  // two land runners (ablation of rule 1): the hub also runs a land it sees in its copy
  pure def canHubLand(x: St, l: int): bool = not(ONE_WRITER) and x.hubUp and hasR(x.hCopy, "land", l) and x.hubLive == Set()
    and not(hasR(x.hCopy, "landed", l)) and not(x.merged.contains(l))
  pure def hubLand(x: St, l: int): St = { ...x, hubLive: Set(l), merges: x.merges.set(l, x.merges.get(l) + 1), merged: x.merged.union(Set(l)) }

  // ---------------- topic node: pull from the hub ----------------
  pure def canPullN(x: St): bool = x.hubUp and x.linkUp and x.nCur < x.hOut.length() and (x.hintN or PULL_TIMER)
  pure def applyN(x: St, r: Row): St =
    if (r.k == "msg") { if (hasR(x.log, "msg", r.id)) x else appendLog(x, r) }
    else if (r.k == "ans") { if (hasK(x.log, "ans") or not(hasK(x.log, "ask"))) x else wake(appendLog(x, r), 1) }
    else if (r.k == "cfg") { ...x, cfgWant: r.v }
    else if (r.k == "close") { ...x, ending: true }
    else if (r.k == "reqdone") wake(x, r.id)
    else if (r.k == "prune") { if (x.pruneSt == "none") { ...x, pruneSt: "todo" } else x }
    else x
  pure def pullNAt(x: St, i: int): St = { ...applyN(x, x.hOut[i]), nCur: i + 1, hintN: i + 1 < x.hOut.length() }
  pure def pullN(x: St): St = pullNAt(x, x.nCur)

  // ---------------- machine agent ----------------
  pure def canPullA(x: St): bool = x.hubUp and x.linkUp and x.aCur < x.hOut.length() and (x.hintA or PULL_TIMER)
  pure def pullA(x: St): St = pullAAt(x, x.aCur)
  pure def pullAAt(x: St, i: int): St = {
    val r = x.hOut[i]
    val y = { ...x, aCur: i + 1, hintA: i + 1 < x.hOut.length(), knows: true }
    if (r.k == "rel") { ...y, relWant: if (r.v > y.relWant) r.v else y.relWant }
    else if (r.k == "grant") { ...y, gVer: r.v, gVal: x.grants[r.v - 1] }
    else if (r.k == "home") { ...y, aHome: r.v }
    else y
  }
  pure def canSync(x: St): bool = not(x.knows) and x.hubUp and x.linkUp and x.aCur == x.hOut.length()

  // ---------------- the wire: a pull reply carries the index it was read at ----------------
  pure def curOf(x: St, rd: str): int = if (rd == "N") x.nCur else if (rd == "A") x.aCur else x.hCopy.length()
  pure def srcLen(x: St, rd: str): int = if (rd == "H") x.log.length() else x.hOut.length()
  pure def canAsk2(x: St, rd: str): bool = if (rd == "N") canPullN(x) else if (rd == "A") canPullA(x) else canPullH(x)
  pure def sendW(x: St, rd: str): St = { ...x, wire: x.wire.append((rd, curOf(x, rd))) }
  pure def pullAt(x: St, rd: str, i: int): St = if (rd == "N") pullNAt(x, i) else if (rd == "A") pullAAt(x, i) else pullHAt(x, i)
  pure def dropW(l: List[(str, int)], i: int): List[(str, int)] = l.slice(0, i).concat(l.slice(i + 1, l.length()))
  pure def deliverW(x: St, i: int): St = {
    val m = x.wire[i]
    val y = { ...x, wire: dropW(x.wire, i) }
    if (not(y.hubUp and y.linkUp) or m._2 >= srcLen(y, m._1)) y
    else if (m._2 == curOf(y, m._1) or not(CURSOR_CHECK)) pullAt(y, m._1, m._2)
    else y
  }

  // I4: release as a wanted record; the launcher's install is a stored step that checks the disk before redoing it
  pure def canBegin(x: St): bool = x.relWant > x.relSeen and x.actStep == "idle" and not(x.memStep)
  pure def begin(x: St): St =
    if (REQ_FIRST) { ...x, actStep: "installing" }
    else { ...x, installs: x.installs.set(x.relWant, x.installs.get(x.relWant) + 1), installed: x.relWant, memStep: true }
  pure def canInstall(x: St): bool = REQ_FIRST and x.actStep == "installing" and x.installed != x.relWant
  pure def install(x: St): St = { ...x, installs: x.installs.set(x.relWant, x.installs.get(x.relWant) + 1), installed: x.relWant }
  pure def canFinish(x: St): bool = x.installed == x.relWant and x.relSeen != x.relWant and (x.actStep == "installing" or x.memStep)
  pure def finish(x: St): St = { ...x, relSeen: x.relWant, actStep: "idle", memStep: false }
  // the node follows the installed release at a tool boundary (a deliberate stop never interrupts a tool)
  pure def canFollow(x: St): bool = x.nodeRel < x.installed and not(x.busy) and x.memTake == 0
  pure def follow(x: St): St = { ...x, nodeRel: x.installed, daemons: 0, starting: 0, cfgSeen: 0, ready: false, bootLeft: BOOTK,
                                 failStarts: 0, quarantined: false, tuiReply: Set(), child: false }

  // sessions should run while the topic is held (TUI lease), open, not quarantined and the agent knows its wanted state
  pure def want(x: St): bool = x.tuiOn and not(x.ending) and not(x.closed) and not(x.quarantined) and x.knows and x.aHome == 1
  pure def pending(x: St): bool = if (EXPECT) x.expect else false
  pure def canStart(x: St): bool = want(x) and x.bootLeft == 0 and x.daemons == 0 and not(pending(x))
                                   and not(QUARANTINE and x.failStarts >= QMAX)
  pure def start(x: St): St =
    if (BAD_BUILD and x.nodeRel == BADREL) {   // I8/I10: the session does not come up
      val f = x.failStarts + 1
      { ...x, failStarts: f, quarantined: QUARANTINE and f >= QMAX, badStarts: x.badStarts + (if (x.tuiOn) 0 else 1) }
    } else { ...x, starting: x.starting + 1, expect: true, badStarts: x.badStarts + (if (x.tuiOn) 0 else 1) }
  pure def appear(x: St): St = {
    val d = x.daemons + 1
    { ...x, daemons: d, starting: x.starting - 1, expect: false, cfgSeen: 0, ready: false,
      maxDaemons: if (d > x.maxDaemons) d else x.maxDaemons }
  }
  pure def canClearExpect(x: St): bool = x.expect and x.starting == 0 and x.daemons == 0   // the pid it started is gone
  pure def canStop(x: St): bool = x.daemons > 0 and not(want(x)) and not(x.busy) and x.memTake == 0 and (BUG_PARENT_FIRST or not(x.child))
  pure def stop(x: St): St = { ...x, daemons: 0, kills: x.kills + (if (x.busy) 1 else 0),
                               parentStopFirst: x.parentStopFirst + (if (x.child) 1 else 0) }
  // the child session (spawned by the parent, a record in the topic store) runs while the parent runs and is wanted
  pure def childOk(x: St): bool = want(x) and x.childWant and x.daemons > 0
  pure def canChildStart(x: St): bool = childOk(x) and not(x.child)
  pure def canChildStop(x: St): bool = x.child and not(want(x) and x.childWant)
  // topic move: the old home stops everything, then writes "released"; the new home starts after it sees that
  pure def canRelease(x: St): bool = x.aHome == 2 and x.daemons == 0 and x.starting == 0 and not(x.child) and not(x.released)
  pure def bWant(x: St): bool = MOVE and x.bKnowsHome and x.tuiOn and not(x.ending) and not(x.closed)
  pure def canBStart(x: St): bool = bWant(x) and x.bDaemons == 0 and (not(HANDOFF_WAIT) or hasR(x.hCopy, "released", 0))
  pure def bStart(x: St): St = {
    val n = 1 + x.daemons
    { ...x, bDaemons: 1, maxHomes: if (n > x.maxHomes) n else x.maxHomes }
  }
  pure def canBStop(x: St): bool = x.bDaemons > 0 and not(bWant(x))
  pure def canTomb(x: St): bool = x.ending and not(x.closed) and x.daemons == 0 and x.starting == 0
  pure def tomb(x: St): St = { ...appendLog(x, rec("closed", 0, 0)), closed: true }

  // I5: a land is a request record; one runner (the machine owning the repo) runs one at a time as a step machine
  pure def live(x: St, l: int): bool = if (REQ_FIRST) x.landSt.get(l) == "running" else x.memLive.contains(l)
  pure def anyLive(x: St): bool = LANDS.exists(l => live(x, l))
  pure def canLandStart(x: St, l: int): bool = x.landSt.get(l) == "new" and not(anyLive(x))
  pure def landStart(x: St, l: int): St =
    if (REQ_FIRST) { ...x, landSt: x.landSt.set(l, "running") }
    else if (x.conflict.contains(l)) { ...x, memLive: x.memLive.union(Set(l)) }
    else { ...x, memLive: x.memLive.union(Set(l)), merges: x.merges.set(l, x.merges.get(l) + 1), merged: x.merged.union(Set(l)) }
  pure def canMerge(x: St, l: int): bool = REQ_FIRST and live(x, l) and not(x.merged.contains(l)) and not(x.conflict.contains(l))
  pure def merge(x: St, l: int): St = { ...x, merges: x.merges.set(l, x.merges.get(l) + 1), merged: x.merged.union(Set(l)) }
  pure def canLandEnd(x: St, l: int): bool = live(x, l) and (x.merged.contains(l) or x.conflict.contains(l))
  pure def landEnd(x: St, l: int): St = {
    val ok = x.merged.contains(l)
    val y = { ...x, memLive: x.memLive.exclude(Set(l)) }
    if (ok) wake({ ...appendLog(y, rec("landed", l, 0)), landSt: y.landSt.set(l, "done") }, 10 + l)
    else if (SEEN_ON_FAIL) wake({ ...appendLog(y, rec("landfail", l, 0)), landSt: y.landSt.set(l, "failed") }, 10 + l)
    else y   // the error goes to a log line only: the record still says running (rule 3 off)
  }

  // ---------------- session ----------------
  pure def canApplyCfg(x: St): bool = x.daemons > 0 and x.cfgSeen != x.cfgWant
  pure def applyCfg(x: St): St = { ...x, cfgSeen: x.cfgWant, ready: true }
  pure def msgsIn(x: St): Set[int] = ALLM.filter(m => hasR(x.log, "msg", m))
  pure def free(x: St): bool = x.daemons > 0 and not(x.busy) and x.memTake == 0 and not(x.ending) and gate(x)
  // REQ_FIRST: mark the message taken (durable) first, then hand it to the model with the turn record
  pure def canTake(x: St, m: int): bool = free(x) and msgsIn(x).contains(m) and not(x.taken.contains(m))
    and not(x.taken.exists(t => not(hasR(x.log, "turn", t))))
  pure def take(x: St, m: int): St =
    if (REQ_FIRST) { ...x, taken: x.taken.union(Set(m)) }
    else { ...x, modelGot: x.modelGot.set(m, x.modelGot.get(m) + 1), busy: true, memTake: m, turnGrant: x.gVal,
           wrongTurns: x.wrongTurns + (if (x.cfgSeen == x.cfgWant) 0 else 1) }
  pure def canHand(x: St, m: int): bool = REQ_FIRST and free(x) and x.taken.contains(m) and not(hasR(x.log, "turn", m))
  pure def hand(x: St, m: int): St =
    { ...appendLog(x, rec("turn", m, 0)), modelGot: x.modelGot.set(m, x.modelGot.get(m) + 1), busy: true, turnGrant: x.gVal,
      wrongTurns: x.wrongTurns + (if (x.cfgSeen == x.cfgWant) 0 else 1) }
  pure def canMark(x: St): bool = x.memTake != 0
  pure def mark(x: St): St = { ...appendLog(x, rec("turn", x.memTake, 0)), taken: x.taken.union(Set(x.memTake)), memTake: 0 }
  pure def turnEnd(x: St): St = { ...x, busy: false }

  // manager requests (the manager session files them during a turn)
  pure def canFile(x: St, r: int): bool = x.daemons > 0 and x.busy and
    (x.mgrReq.get(r) == "none" or (x.mgrReq.get(r) == "dropped" and x.mgrAtt.get(r) < 2))
  pure def file(x: St, r: int): St = {
    val y = { ...x, mgrAtt: x.mgrAtt.set(r, x.mgrAtt.get(r) + 1) }
    if (REQ_RECORDS or (x.hubUp and x.linkUp and x.bootLeft == 0)) { ...appendLog(y, rec("req", r, 0)), mgrReq: y.mgrReq.set(r, "filed") }
    else { ...y, mgrReq: y.mgrReq.set(r, "dropped"), noRoute: y.noRoute + 1 }   // I4: "no route" while the target boots
  }
  // the manager takes wakes: by cursor over wake records (a crash before the cursor moves loses nothing), or pushes
  pure def wakesIn(x: St): Set[int] = x.log.foldl(Set(), (a, r) => if (r.k == "wake") a.union(Set(r.id)) else a)
  pure def canMgrRead(x: St): bool = x.daemons > 0 and (if (WAKE_RECORD) not(wakesIn(x).subseteq(x.mgrKnows)) else x.wakeQ != Set())
  pure def mgrRead(x: St): St =
    if (WAKE_RECORD) { ...x, mgrKnows: x.mgrKnows.union(wakesIn(x)) }
    else { ...x, mgrKnows: x.mgrKnows.union(x.wakeQ), wakeQ: Set() }
  // I7: the wake reader crashes while handling: a record stays unread (cursor unmoved), a push is gone
  pure def readerCrash(x: St): St = if (WAKE_RECORD) x else { ...x, wakeQ: Set() }

  // ---------------- card, flow, TUI ----------------
  pure def canAsk(x: St): bool = x.busy and not(hasK(x.log, "ask"))
  pure def canWebAnswer(x: St): bool = not(LILI_AWAY) and x.hubUp and hasR(x.hCopy, "ask", 800) and not(x.hubAnswered)
  pure def webAnswer(x: St): St = { ...pushOut(x, rec("ans", 790, 0)), hubAnswered: true }
  pure def canFlow(x: St): bool = hasK(x.log, "ans") and not(hasK(x.log, "adv"))
  pure def canTui(x: St, op: int): bool = not(LILI_AWAY) and x.tuiOn and not(x.tuiReq.contains(op)) and not(x.tuiOk.contains(op))
    and (op == 1 or (hasK(x.log, "ask") and not(hasK(x.log, "ans"))))
  // the node applies a TUI request once per client id (memo in the topic store): no hub on this path
  pure def nodeTui(x: St, op: int): St = {
    val id = if (op == 1) TID else 791
    val y = { ...x, tuiReply: x.tuiReply.union(Set(op)), tuiMemo: x.tuiMemo.union(Set(id)) }
    if (x.tuiMemo.contains(id)) y
    else if (op == 1) appendLog(y, rec("msg", TID, 0))
    else if (hasK(x.log, "ans")) y
    else wake(appendLog(y, rec("ans", 791, 0)), 1)
  }
  pure def tuiRecv(x: St, op: int): St =
    { ...x, tuiReply: x.tuiReply.exclude(Set(op)), tuiReq: x.tuiReq.exclude(Set(op)), tuiOk: x.tuiOk.union(Set(op)) }

  // ---------------- tool calls under grants (access) ----------------
  // a write tool call: allowed by the grant the machine store holds now (or, ablation, the copy taken at turn start)
  pure def call(x: St): St = {
    val allowed = if (GRANT_AT_CALL) x.gVal == 1 else x.turnGrant == 1
    { ...x, calledAt: x.gVer, badWrites: x.badWrites + (if (allowed and x.gVal == 0) 1 else 0),
      staleDenies: x.staleDenies + (if (not(allowed) and x.gVal == 1) 1 else 0) }
  }

  // ---------------- watched job (c11) ----------------
  // The session starts a job and registers a watch (a record in the topic store). The job ends with exit 0 and a clean
  // output ("ok"), exit 0 with a traceback in its output ("marker", a wrapper that ends with echo), or a nonzero exit.
  // With WATCH_RULES the topic's home decides from the scheduler state plus a scan of the whole output, and a job past
  // its deadline wakes the owner too. Ablation: the agent's hand check reads a log tail (misses the marker) and a broken
  // check or a hung job never wakes anyone.
  pure def jobStart(x: St): St = { ...appendLog(x, rec("watch", 50, 0)), jobSt: "running" }
  pure def canWatch(x: St): bool = x.watchSaid == "none" and (
    if (WATCH_RULES) x.jobSt == "ended" or x.jobSt == "hung"
    else x.jobSt == "ended" and not(x.watchBroken))
  pure def watchCheck(x: St): St = {
    val said = if (x.jobSt == "hung") "deadline"
               else if (WATCH_RULES) (if (x.jobOut == "ok") "done" else "failed")
               else (if (x.jobOut == "exit") "failed" else "done")
    wake({ ...appendLog(x, rec("watched", 50, 0)), watchSaid: said }, 50)
  }

  // ---------------- background task (a record; its process may die) ----------------
  pure def taskStart(x: St): St = { ...appendLog(x, rec("task", 30, 0)), taskSt: "running" }
  pure def taskDone(x: St): St = wake({ ...appendLog(x, rec("taskdone", 30, 0)), taskSt: "done" }, 30)
  // the owner's loop sees a running task record with no process: it records the loss (rule 3) and wakes the manager
  pure def canReap(x: St): bool = SEEN_ON_FAIL and x.taskSt == "orphan"
  pure def reap(x: St): St = wake({ ...appendLog(x, rec("tasklost", 30, 0)), taskSt: "lost" }, 30)

  // ---------------- schedule: fires once, delivers message SID ----------------
  pure def canFire(x: St): bool = x.schedSt == "set" and not(x.memFired) and not(x.ending) and not(x.closed)
  pure def fire(x: St): St =
    if (REQ_FIRST) { ...appendLog(appendLog(x, rec("fired", 40, 0)), rec("msg", SID, 0)), schedSt: "fired" }  // one transaction
    else { ...appendLog(x, rec("msg", SID, 0)), memFired: true }
  pure def markFired(x: St): St = { ...appendLog(x, rec("fired", 40, 0)), schedSt: "fired", memFired: false }

  // ---------------- prune: a declared request the node runs ----------------
  pure def canPruneDo(x: St): bool = x.pruneSt == "todo" and not(x.ending) and (if (REQ_FIRST) not(x.pruned) else not(x.memPrune))
  pure def pruneDo(x: St): St = { ...x, pruned: true, memPrune: true, pruneRuns: x.pruneRuns + 1 }
  // rule 8: an ending topic resolves its open requests as cancelled (a record), it never leaves them open
  pure def canPruneCancel(x: St): bool = x.pruneSt == "todo" and x.ending and not(x.pruned) and not(x.memPrune)
  pure def pruneCancel(x: St): St = wake({ ...appendLog(x, rec("prunedone", 23, 1)), pruneSt: "cancelled" }, 23)
  pure def canPruneEnd(x: St): bool = x.pruneSt == "todo" and (if (REQ_FIRST) x.pruned else x.memPrune)
  pure def pruneEnd(x: St): St = wake({ ...appendLog(x, rec("prunedone", 23, 0)), pruneSt: "done", memPrune: false }, 23)

  // ---------------- faults ----------------
  pure def nodeRestart(x: St): St =
    { ...cutVolatile(x), linkUp: false, nodeRel: x.installed, daemons: 0, starting: 0, busy: false, memTake: 0,
      cfgSeen: 0, ready: false, bootLeft: BOOTK, tuiReply: Set(), child: false, memFired: false, memPrune: false,
      taskSt: if (x.taskSt == "running") "orphan" else x.taskSt }
  // I11: the agent restarts; with a durable machine store nothing is lost, else grants and wanted state are gone
  pure def agentRestart(x: St): St = {
    val y = { ...x, memStep: false, memLive: Set(), hintA: false }
    if (STATIC) y
    else { ...y, lapses: y.lapses + (if (x.gVal == 1 and x.grants[x.grants.length() - 1] == 1) 1 else 0),
           gVal: 0, gVer: 0, aCur: 0, knows: false }
  }
  pure def relaunch(x: St): St = { ...x, cfgSeen: 0, ready: false, busy: false, memTake: 0 }
  pure def hubRestart(x: St): St = { ...cutVolatile(x), linkUp: false, dispSub: false, cacheOk: false }


  // crash points: each half-done state (both designs) gets one crash in the drain, the worst moment for it
  pure def points(x: St): Set[str] = Set(
      if (x.memTake != 0 or x.taken.exists(t => not(hasR(x.log, "turn", t)))) "take" else "",
      if (x.memStep or x.actStep == "installing") "install" else "",
      if (x.memLive != Set() or LANDS.exists(l => x.landSt.get(l) == "running")) "land" else "",
      if (x.memFired or x.memPrune or (x.pruned and x.pruneSt == "todo")) "fire" else "",
      if (x.wakeQ != Set() or not(wakesIn(x).subseteq(x.mgrKnows))) "wake" else "",
      if (x.hCopy.length() > 1) "copy" else "")
    .exclude(Set("")).exclude(x.crashed)
  pure def crashAt(x: St, p: str): St = {
    val y = { ...x, crashed: x.crashed.union(Set(p)) }
    if (p == "take" or p == "fire") nodeRestart(y)
    else if (p == "install" or p == "land") agentRestart(y)
    else if (p == "wake") readerCrash(y)
    else { ...y, hCopy: removeAt(y.hCopy, 0), copyHurt: true }   // copy: the hub loses a row of its copy
  }

  // ---------------- state machine ----------------
  var s: St

  action init = s' = {
    clock: 0, faults: 0,
    hubUp: not(HUB_GONE), linkUp: not(HUB_GONE), hintN: false, hintA: false, hintH: false,
    // Lili granted once before the run; the machine has already pulled it
    hOut: List(rec("grant", 0, 1)), hCopy: List(), relWanted: 1, cfgHub: 1, grants: List(1),
    hubDone: Set(), hubCard: Set(), hubAnswered: false, hubLive: Set(), closedAsked: false,
    cacheOk: true, wState: MSGS.mapBy(w => "none"), draft: MSGS.mapBy(w => true), shownN: 0, dispSub: true, dotShown: false,
    log: List(), nCur: 1, cfgWant: 1, taken: Set(), tuiMemo: Set(), ending: false, closed: false,
    landSt: LANDS.mapBy(l => "none"), mgrReq: REQS.mapBy(r => "none"), mgrAtt: REQS.mapBy(r => 0), mgrKnows: Set(), claims: 0,
    bootLeft: BOOTK, nodeRel: 1, daemons: 0, starting: 0, busy: false, memTake: 0,
    cfgSeen: 0, ready: false, tuiOn: true, tuiReq: Set(), tuiReply: Set(), tuiOk: Set(), wakeQ: Set(), wakeHeld: Set(),
    aCur: 1, relWant: 1, installed: 1, relSeen: 1, actStep: "idle", memStep: false, expect: false,
    failStarts: 0, quarantined: false, gVer: 1, gVal: 1, knows: true, memLive: Set(), merged: Set(), conflict: Set(),
    modelGot: ALLM.mapBy(m => 0), installs: 1.to(4).mapBy(r => 0), merges: LANDS.mapBy(l => 0), adhocRuns: 0,
    wrongTurns: 0, kills: 0, noRoute: 0, unauth: 0, liliDeclared: 0, lapses: 0,
    refused: Set(), maxDaemons: 0, badStarts: 0,
    wire: List(), tuiShown: 0, child: false, childWant: false, parentStopFirst: 0, turnGrant: 1, calledAt: 1, badWrites: 0, staleDenies: 0,
    taskSt: "none", schedSt: "none", memFired: false, pruneSt: "none", pruned: false, memPrune: false, pruneRuns: 0,
    homeWant: 1, aHome: 1, bKnowsHome: false, bDaemons: 0, released: false, maxHomes: 0, copyHurt: false, crashed: Set(),
    jobSt: "none", jobOut: "none", watchBroken: false, watchSaid: "none"
  }

  action go(nx: St): bool = s' = { ...nx, clock: s.clock + 1, bootLeft: if (nx.bootLeft > 0) nx.bootLeft - 1 else 0 }
  action fault(name: str, nx: St): bool = all {
    s.faults < MAXFAULT, FAULTS.contains(name),
    s' = { ...nx, clock: s.clock + 1, faults: s.faults + 1, bootLeft: if (nx.bootLeft > 0) nx.bootLeft - 1 else 0 }
  }

  // every protocol step (enabled in chaos; the drain runs them in a fixed order)
  action protocol = any {
    all { canPullN(s), go(pullN(s)) },
    all { canPullA(s), go(pullA(s)) },
    all { canSync(s), go({ ...s, knows: true }) },
    all { canPullH(s), go(pullH(s)) },
    all { COPY_CHECK, s.hubUp, s.linkUp, copyBad(s), go(rebuild(s)) },
    all { canDispLive(s), go({ ...s, shownN: s.shownN + 1, dotShown: s.busy }) },
    all { canDispPull(s), go(dispPull(s)) },
    all { MSGS.exists(w => canWebSee(s, w)), nondet w = MSGS.filter(w => canWebSee(s, w)).oneOf() go({ ...s, wState: s.wState.set(w, "delivered") }) },
    all { REQS.exists(r => canPolicy(s, r)), nondet r = REQS.filter(r => canPolicy(s, r)).oneOf() go(policy(s, r)) },
    all { LANDS.exists(l => canHubLand(s, l)), nondet l = LANDS.filter(l => canHubLand(s, l)).oneOf() go(hubLand(s, l)) },
    all { s.hubLive != Set(), go({ ...s, hubLive: Set() }) },
    all { canBegin(s), go(begin(s)) },
    all { canInstall(s), go(install(s)) },
    all { canFinish(s), go(finish(s)) },
    all { canFollow(s), go(follow(s)) },
    all { canStart(s), go(start(s)) },
    all { s.starting > 0, go(appear(s)) },
    all { canClearExpect(s), go({ ...s, expect: false }) },
    all { canStop(s), go(stop(s)) },
    all { canTomb(s), go(tomb(s)) },
    all { canApplyCfg(s), go(applyCfg(s)) },
    all { ALLM.exists(m => canHand(s, m)), nondet m = ALLM.filter(m => canHand(s, m)).oneOf() go(hand(s, m)) },
    all { canMark(s), go(mark(s)) },
    all { ALLM.exists(m => canTake(s, m)), nondet m = ALLM.filter(m => canTake(s, m)).oneOf() go(take(s, m)) },
    all { canFlow(s), go(appendLog(s, rec("adv", 850, 0))) },
    all { LANDS.exists(l => canLandStart(s, l)), nondet l = LANDS.filter(l => canLandStart(s, l)).oneOf() go(landStart(s, l)) },
    all { LANDS.exists(l => canMerge(s, l)), nondet l = LANDS.filter(l => canMerge(s, l)).oneOf() go(merge(s, l)) },
    all { LANDS.exists(l => canLandEnd(s, l)), nondet l = LANDS.filter(l => canLandEnd(s, l)).oneOf() go(landEnd(s, l)) },
    all { canMgrRead(s), go(mgrRead(s)) },
    all { s.tuiReq.exclude(s.tuiReply).size() > 0, nondet o = s.tuiReq.exclude(s.tuiReply).oneOf() go(nodeTui(s, o)) },
    all { s.tuiReply.size() > 0, nondet o = s.tuiReply.oneOf() go(tuiRecv(s, o)) },
    all { REQS.exists(r => canLili(s, r)), nondet r = REQS.filter(r => canLili(s, r)).oneOf() go(lili(s, r)) },
    all { canPruneClose(s), go(pruneClose(s)) },
    all { canPruneDo(s), go(pruneDo(s)) },
    all { canPruneEnd(s), go(pruneEnd(s)) },
    all { ENDING_STATE, canPruneCancel(s), go(pruneCancel(s)) },
    all { canReap(s), go(reap(s)) },
    all { canFire(s), go(fire(s)) },
    all { s.memFired, go(markFired(s)) },
    all { canChildStart(s), go({ ...s, child: true }) },
    all { canChildStop(s), go({ ...s, child: false }) },
    all { canRelease(s), go({ ...appendLog(s, rec("released", 0, 0)), released: true }) },
    all { MOVE, s.homeWant == 2, not(s.bKnowsHome), s.hubUp, go({ ...s, bKnowsHome: true }) },
    all { canBStart(s), go(bStart(s)) },
    all { canBStop(s), go({ ...s, bDaemons: 0 }) },
    all { s.tuiOn, s.tuiShown < s.log.length(), go({ ...s, tuiShown: s.tuiShown + 1 }) },
    // the wire: a pull request goes out with the reader's cursor; replies arrive in any order
    all { Set("N", "A", "H").exists(rd => canAsk2(s, rd)), s.wire.length() < 3,
          nondet rd = Set("N", "A", "H").filter(rd => canAsk2(s, rd)).oneOf() go(sendW(s, rd)) },
    all { s.wire.length() > 0, nondet i = s.wire.indices().oneOf() go(deliverW(s, i)) },
  }

  action chaos = any {
    protocol,
    // user and agent work
    all { s.busy, go(turnEnd(s)) },
    all { MSGS.exists(w => s.wState.get(w) == "none"),
          nondet w = MSGS.filter(w => s.wState.get(w) == "none").oneOf() nondet lost = Set(true, false).oneOf() go(webSendL(s, w, lost)) },
    all { s.hubUp, s.cfgHub < 2, go(pushOut({ ...s, cfgHub: 2 }, rec("cfg", 0, 2))) },   // I6: Lili changes model/effort
    all { s.hubUp, s.grants.length() < 3, nondet g = Set(0, 1).oneOf()
          go(pushOut({ ...s, grants: s.grants.append(g) }, rec("grant", 0, s.grants.length() + 1))) },
    all { canAsk(s), go(appendLog(s, rec("ask", 800, 0))) },
    all { canWebAnswer(s), go(webAnswer(s)) },
    all { s.busy, LANDS.exists(l => s.landSt.get(l) == "none"),
          nondet l = LANDS.filter(l => s.landSt.get(l) == "none").oneOf() go({ ...appendLog(s, rec("land", l, 0)), landSt: s.landSt.set(l, "new") }) },
    all { REQS.exists(r => canFile(s, r)), nondet r = REQS.filter(r => canFile(s, r)).oneOf() go(file(s, r)) },
    all { s.busy, s.claims < 1, go({ ...appendLog(s, rec("claim", 1, 0)), claims: 1 }) },   // I7: a session writes a claim
    all { OPS_ANY(s), nondet o = Set(1, 2).filter(o => canTui(s, o)).oneOf() go({ ...s, tuiReq: s.tuiReq.union(Set(o)) }) },
    all { CLOSE, ENDING_STATE, s.hubUp, not(s.closedAsked), go(pushOut({ ...s, closedAsked: true }, rec("close", 0, 0))) },
    all { CLOSE, not(ENDING_STATE), s.hubUp, not(s.closedAsked), go({ ...s, closedAsked: true }) },   // deleted at the hub only
    all { not(s.hubUp), not(HUB_GONE), go({ ...s, hubUp: true }) },
    all { s.hubUp, not(s.linkUp), go({ ...s, linkUp: true, hintN: true, hintA: true, hintH: true }) },
    all { not(s.tuiOn), go({ ...s, tuiOn: true }) },
    all { s.busy, go(call(s)) },                                                             // a write tool call
    all { s.busy, not(s.childWant), go({ ...appendLog(s, rec("spawn", 60, 0)), childWant: true }) },   // spawn a child
    all { s.busy, s.taskSt == "none", go(taskStart(s)) },
    all { s.busy, s.jobSt == "none", go(jobStart(s)) },
    all { s.jobSt == "running", nondet o = Set("ok", "marker", "exit").oneOf() go({ ...s, jobSt: "ended", jobOut: o }) },
    all { canWatch(s), go(watchCheck(s)) },
    all { s.busy, s.schedSt == "none", go({ ...appendLog(s, rec("sched", 40, 0)), schedSt: "set" }) },
    all { MOVE, s.hubUp, s.homeWant == 1, go(pushOut({ ...s, homeWant: 2 }, rec("home", 0, 2))) },   // Lili moves the topic
    // faults
    fault("node_restart", nodeRestart(s)),
    fault("agent_restart", agentRestart(s)),
    all { s.daemons > 0, fault("relaunch", relaunch(s)) },
    all { s.hubUp, fault("hub_restart", hubRestart(s)) },
    all { s.hubUp, fault("hub_down", { ...hubRestart(s), hubUp: false }) },
    all { s.linkUp, fault("flap", { ...cutVolatile(s), linkUp: false }) },
    fault("hint_drop", { ...s, hintN: false, hintA: false, hintH: false }),
    all { s.starting > 0, fault("spawn_lost", { ...s, starting: 0 }) },
    all { s.hCopy.length() > 0, nondet i = s.hCopy.indices().oneOf() fault("copy_loss", { ...s, hCopy: removeAt(s.hCopy, i), copyHurt: true }) },
    all { MSGS.exists(w => s.wState.get(w) == "none"), not(HUB_GONE),
          nondet w = MSGS.filter(w => s.wState.get(w) == "none").oneOf() fault("catalog", webSendNoOwner(s, w)) },
    all { s.tuiOn, fault("lapse", { ...s, tuiOn: false }) },
    all { s.dispSub, fault("pubsub", { ...s, dispSub: false }) },
    all { s.cacheOk, fault("cache_loss", { ...s, cacheOk: false }) },
    all { LANDS.exists(l => not(s.merged.contains(l)) and not(s.conflict.contains(l))),
          nondet l = LANDS.filter(l => not(s.merged.contains(l))).oneOf() fault("conflict", { ...s, conflict: s.conflict.union(Set(l)) }) },
    all { s.tuiReply.size() > 0, fault("tui_restart", { ...s, tuiReply: Set() }) },
    fault("reader_crash", readerCrash(s)),
    all { s.wire.length() > 0, nondet i = s.wire.indices().oneOf() fault("drop", { ...s, wire: dropW(s.wire, i) }) },
    all { s.wire.length() > 0, nondet i = s.wire.indices().oneOf() fault("dup", { ...s, wire: s.wire.append(s.wire[i]) }) },
    // the hub restarts and loses rows nobody has read yet (only possible if it answered before its disk write)
    all { not(HUB_DURABLE), s.hOut.length() > s.nCur, s.hOut.length() > s.aCur,
          fault("hub_lose", { ...hubRestart(s), hOut: s.hOut.slice(0, s.hOut.length() - 1) }) },
    all { s.taskSt == "running", fault("task_kill", { ...s, taskSt: "orphan" }) },
    all { s.jobSt != "none", not(s.watchBroken), fault("watch_broken", { ...s, watchBroken: true }) },
    all { s.jobSt == "running", fault("job_hang", { ...s, jobSt: "hung" }) },
  }
  pure def OPS_ANY(x: St): bool = Set(1, 2).exists(o => canTui(x, o))

  // fault-free recovery: a fixed fair schedule (connect, pulls, owners' loops, then users finish what they started)
  action drain =
    if (CRASH_POINTS and points(s) != Set()) { nondet p = points(s).oneOf() go(crashAt(s, p)) }
    else if (not(s.hubUp) and not(HUB_GONE)) go({ ...s, hubUp: true })
    else if (s.hubUp and not(s.linkUp)) go({ ...s, linkUp: true, hintN: true, hintA: true, hintH: true })
    else if (not(s.tuiOn)) go({ ...s, tuiOn: true })
    else if (s.tuiReply.size() > 0) { nondet o = s.tuiReply.oneOf() go(tuiRecv(s, o)) }
    else if (s.tuiReq.exclude(s.tuiReply).size() > 0) { nondet o = s.tuiReq.exclude(s.tuiReply).oneOf() go(nodeTui(s, o)) }
    else if (s.wire.length() > 0) go(deliverW(s, 0))
    else if (canPullN(s)) go(pullN(s))
    else if (canPullA(s)) go(pullA(s))
    else if (canSync(s)) go({ ...s, knows: true })
    else if (canPullH(s)) go(pullH(s))
    else if (COPY_CHECK and s.hubUp and s.linkUp and copyBad(s)) go(rebuild(s))
    else if (canDispLive(s)) go({ ...s, shownN: s.shownN + 1, dotShown: s.busy })
    else if (canDispPull(s)) go(dispPull(s))
    else if (MSGS.exists(w => canWebSee(s, w))) { nondet w = MSGS.filter(w => canWebSee(s, w)).oneOf() go({ ...s, wState: s.wState.set(w, "delivered") }) }
    else if (s.hubLive != Set()) go({ ...s, hubLive: Set() })
    else drain2
  action drain2 =
    if (false) go(s)
    else if (canFinish(s)) go(finish(s))
    else if (canInstall(s)) go(install(s))
    else if (canBegin(s)) go(begin(s))
    else if (canFollow(s)) go(follow(s))
    else if (BAD_BUILD and s.quarantined and s.hubUp and s.relWanted == BADREL)   // the seen record shows why: Lili ships a fix
      go(pushOut({ ...s, relWanted: BADREL + 1 }, rec("rel", 0, BADREL + 1)))
    else if (canClearExpect(s)) go({ ...s, expect: false })
    else if (s.starting > 0) go(appear(s))
    else if (canStart(s)) go(start(s))
    else if (canStop(s)) go(stop(s))   // tried first: the rule, not the order, must keep the parent waiting
    else if (canChildStop(s)) go({ ...s, child: false })
    else if (canRelease(s)) go({ ...appendLog(s, rec("released", 0, 0)), released: true })
    else if (MOVE and s.homeWant == 2 and not(s.bKnowsHome) and s.hubUp) go({ ...s, bKnowsHome: true })
    else if (canBStop(s)) go({ ...s, bDaemons: 0 })
    else if (canBStart(s)) go(bStart(s))
    else if (canChildStart(s)) go({ ...s, child: true })
    else drain3
  action drain3 =
    if (false) go(s)
    else if (canTomb(s)) go(tomb(s))
    else if (canApplyCfg(s)) go(applyCfg(s))
    else if (canMark(s)) go(mark(s))
    else if (s.taskSt == "running") go(if (TASK_DIES) { ...s, taskSt: "orphan" } else taskDone(s))
    else if (canReap(s)) go(reap(s))
    else if (s.jobSt == "running") { nondet o = Set("ok", "marker", "exit").oneOf() go(if (TASK_DIES) { ...s, jobSt: "hung" } else { ...s, jobSt: "ended", jobOut: o }) }
    else if (canWatch(s)) go(watchCheck(s))
    else if (s.memFired) go(markFired(s))
    else if (canFire(s)) go(fire(s))
    else if (canPruneDo(s)) go(pruneDo(s))
    else if (canPruneEnd(s)) go(pruneEnd(s))
    else if (ENDING_STATE and canPruneCancel(s)) go(pruneCancel(s))
    else if (canPruneClose(s)) go(pruneClose(s))
    else if (s.tuiOn and s.tuiShown < s.log.length()) go({ ...s, tuiShown: s.tuiShown + 1 })
    else if (s.busy and s.calledAt != s.gVer) go(call(s))   // the agent writes once more after its grant changed mid-turn
    else if (s.busy) go(turnEnd(s))
    else if (ALLM.exists(m => canHand(s, m))) { nondet m = ALLM.filter(m => canHand(s, m)).oneOf() go(hand(s, m)) }
    else if (ALLM.exists(m => canTake(s, m))) { nondet m = ALLM.filter(m => canTake(s, m)).oneOf() go(take(s, m)) }
    else if (canFlow(s)) go(appendLog(s, rec("adv", 850, 0)))
    else if (LANDS.exists(l => canLandEnd(s, l))) { nondet l = LANDS.filter(l => canLandEnd(s, l)).oneOf() go(landEnd(s, l)) }
    else if (LANDS.exists(l => canMerge(s, l))) { nondet l = LANDS.filter(l => canMerge(s, l)).oneOf() go(merge(s, l)) }
    else if (LANDS.exists(l => canLandStart(s, l))) { nondet l = LANDS.filter(l => canLandStart(s, l)).oneOf() go(landStart(s, l)) }
    else if (REQS.exists(r => canPolicy(s, r))) { nondet r = REQS.filter(r => canPolicy(s, r)).oneOf() go(policy(s, r)) }
    else if (REQS.exists(r => canLili(s, r))) { nondet r = REQS.filter(r => canLili(s, r)).oneOf() go(lili(s, r)) }
    else if (canMgrRead(s)) go(mgrRead(s))
    else if (canWebAnswer(s) and not(hasK(s.log, "ans"))) go(webAnswer(s))
    else if (not(s.hubUp) and canTui(s, 2)) go({ ...s, tuiReq: s.tuiReq.union(Set(2)) })
    else if (CLOSE and ENDING_STATE and s.hubUp and not(s.closedAsked)) go(pushOut({ ...s, closedAsked: true }, rec("close", 0, 0)))
    else if (CLOSE and not(ENDING_STATE) and s.hubUp and not(s.closedAsked)) go({ ...s, closedAsked: true })
    // a refused manager request is retried once the target is ready
    else if (s.daemons > 0 and REQS.exists(r => s.mgrReq.get(r) == "dropped" and s.mgrAtt.get(r) < 2) and s.hubUp and s.linkUp and s.bootLeft == 0) {
      nondet r = REQS.filter(r => s.mgrReq.get(r) == "dropped" and s.mgrAtt.get(r) < 2).oneOf()
      go({ ...file({ ...s, busy: true }, r), busy: false })
    }
    else go(s)

  action step = if (s.clock < T1) chaos else drain

  // ---------------- properties ----------------
  pure def allMsgs(x: St): Set[int] = MSGS.filter(w => x.wState.get(w) != "none" and x.wState.get(w) != "failed")
    .union(if (x.tuiOk.contains(1) or x.tuiMemo.contains(TID)) Set(TID) else Set())
    .union(if (hasR(x.log, "msg", SID)) Set(SID) else Set())
  pure def outcomes(x: St): Set[int] =
    (if (hasK(x.log, "ans")) Set(1) else Set())
      .union(LANDS.filter(l => x.landSt.get(l) == "done" or x.landSt.get(l) == "failed").map(l => 10 + l))
      .union(x.hubDone.filter(r => x.nCur >= x.hOut.length()))
      .union(if (x.taskSt == "done" or x.taskSt == "lost") Set(30) else Set())
      .union(if (x.watchSaid != "none") Set(50) else Set())

  // ----- safety, every state -----
  val CopyFromHome = rowKeys(s.hCopy).subseteq(rowKeys(s.log)) and s.hCopy.indices().forall(i => s.hCopy[i].v != 9)  // I3 I7: no row the home lacks
  val NoDupRows = noDupRows(s.log) and (s.copyHurt or noDupRows(s.hCopy))                       // I9: one bubble per message
  val AtMostOnceToModel = ALLM.forall(m => s.modelGot.get(m) <= 1)  // I2: exactly-once to the model
  val NeverRefused = s.refused == Set()                                            // I2: no "Not sent" toast
  val DraftOnlyOnAccept = MSGS.forall(w => s.draft.get(w) or hasR(s.hOut, "msg", w) or hasR(s.log, "msg", w) or hasR(s.hCopy, "msg", w))
  val StatusTruthful = MSGS.forall(w => s.wState.get(w) != "delivered" or s.modelGot.get(w) >= 1)  // I9
  val DisplayNoHole = (s.copyHurt and not(NODE_PAGES)) or s.shownN <= pageSrc(s).length()
  val SingleDaemon = s.maxDaemons <= 1                                             // lifecycle
  val NoKillMidTool = s.kills == 0                                                 // lifecycle, lease
  val StartOnlyLeased = s.badStarts == 0                                           // lease
  val NoWrongModelTurn = s.wrongTurns == 0                                         // I6
  val NoBootRefusal = s.noRoute == 0                                               // I4 (83 s no route)
  val NoUnauthorizedRun = s.unauth == 0                                            // ops
  val NoLiliForDeclared = s.liliDeclared == 0 and not(s.hubCard.contains(21))      // I5 I11: declared work never waits on Lili
  val OneInstallEach = 1.to(4).forall(r => s.installs.get(r) <= 1)                 // I4: one restart per release
  val OneMergeEach = LANDS.forall(l => s.merges.get(l) <= 1)                       // I5
  val OneLive = LANDS.filter(l => live(s, l)).size() + s.hubLive.size() <= 1       // land
  val GrantWithinWanted = s.gVer <= s.grants.length() and (s.gVer == 0 or s.gVal == s.grants[s.gVer - 1])  // access
  val GrantNoLapse = s.lapses == 0                                                 // I4 I11
  val CrashLoopBounded = s.failStarts <= QMAX                                      // I8 I10
  val CopyIsPrefix = s.copyHurt or isPrefix(s.hCopy, s.log)                      // link ReplicaIsPrefix (until a copy_loss is repaired)
  val NotSentMeansNotSent = MSGS.forall(w => s.wState.get(w) != "failed" or not(hasR(s.log, "msg", w) or hasR(s.hOut, "msg", w)))
  val NoWriteOutsideGrant = s.badWrites == 0                                       // access: no write after the grant was revoked
  val GrantAppliedByNextCall = s.staleDenies == 0                                  // access: a new grant holds from the next call
  val ChildStopsFirst = s.parentStopFirst == 0                                     // swarm close order: deepest first
  val StaleCardNeverBlocks = s.hubCard.intersect(s.hubDone) == Set()           // ops: a card for a resolved request never stays open
  val OneHome = s.maxHomes <= 1                                                    // move: never two machines running the topic
  val OneRunEach = s.pruneRuns <= 1                                                // ops: one run per request (prune)
  val TuiNoHole = s.tuiShown <= s.log.length()                                     // TUI view is a cursor into the topic log
  val NoFalseDone = s.watchSaid != "done" or s.jobOut == "ok"                     // c11: "done" only for a clean job
  val OnceEach = cnt(s.log, "ans", 790) + cnt(s.log, "ans", 791) <= 1 and cnt(s.log, "adv", 850) <= 1
                 and cnt(s.log, "msg", TID) <= 1 and cnt(s.log, "msg", SID) <= 1 and cnt(s.log, "fired", 40) <= 1

  // ----- liveness, after the drain -----
  val after = s.clock >= T2
  val CopyConverges = not(after) or HUB_GONE or s.hCopy == s.log                   // I3 I7 (claims included)
  val DisplayCurrent = not(after) or (s.shownN == s.log.length() and s.dotShown == s.busy)  // I1 I9
  val SendsDelivered = not(after) or CLOSE or s.quarantined or s.aHome == 2 or allMsgs(s).forall(m => s.modelGot.get(m) == 1)  // I2 I9
  val PageSaysDelivered = not(after) or CLOSE or s.quarantined or s.aHome == 2 or MSGS.forall(w => s.wState.get(w) == "none" or s.wState.get(w) == "delivered")
  val CfgConverges = not(after) or s.daemons == 0 or s.cfgSeen == s.cfgWant         // I6: picks made during start hold
  val OneRelease = not(after) or HUB_GONE or (s.relSeen == s.relWanted and s.nodeRel == s.relWanted)  // I4
  val GrantConverges = not(after) or HUB_GONE or s.gVer == s.grants.length()        // I4 I11
  val SessionRuns = not(after) or not(want(s)) or s.daemons == 1                   // lifecycle ResumeNotLost, I8
  val LandsRecorded = not(after) or LANDS.forall(l => s.landSt.get(l) == "none" or s.landSt.get(l) == "done" or s.landSt.get(l) == "failed")
  val NoLostLand = not(after) or LANDS.forall(l => s.landSt.get(l) != "done" or s.merged.contains(l))
  val RequestsResolve = not(after) or HUB_GONE or REQS.forall(r => s.mgrReq.get(r) == "none" or s.hubDone.contains(r)
                                         or (LILI_AWAY and s.hubCard.contains(r)))
  val ManagerSeesOutcome = not(after) or s.daemons == 0 or outcomes(s).subseteq(s.mgrKnows)   // I7 (wakes), I5
  val CardResolves = not(after) or LILI_AWAY or CLOSE or not(hasK(s.log, "ask")) or (hasK(s.log, "ans") and hasK(s.log, "adv"))
  val TuiWorks = not(after) or s.tuiReq == Set()
  val CloseStopsAll = not(after) or not(CLOSE) or (s.closed and s.daemons == 0 and not(s.child) and (HUB_GONE or hasR(s.hCopy, "closed", 0)))
  val QuarantineCleared = not(after) or HUB_GONE or not(s.quarantined)              // I8 I10: shown, then fixed by a release
  val ChildRuns = not(after) or not(childOk(s)) or s.child                     // a spawned child runs while its parent does
  val TaskResolves = not(after) or (s.taskSt != "running" and s.taskSt != "orphan")   // a killed task is recorded, never stuck
  val ScheduleFires = not(after) or CLOSE or s.schedSt != "set" or s.memFired   // fires once (Rust and Elixir paths merged)
  val PruneDone = not(after) or HUB_GONE or (LILI_AWAY and not(DECLARED)) or s.mgrReq.get(23) == "none" or s.pruneSt == "done" or s.pruneSt == "cancelled"
  val MovedRuns = not(after) or not(bWant(s)) or s.bDaemons == 1             // the new home runs the topic
  val WatchResolves = not(after) or (s.jobSt != "ended" and s.jobSt != "hung") or s.watchSaid != "none"   // c11
  val TuiCurrent = not(after) or not(s.tuiOn) or s.tuiShown == s.log.length()  // TUI view current, with or without the hub
  // witness, expected violated: with the hub down all run, a TUI message was handled, a card answered, a flow advanced
  val HubDownWitness = not(after and not(s.hubUp) and hasK(s.log, "adv") and s.modelGot.get(TID) == 1)

  // reachability witnesses: each is expected to be violated (the feature happens in some run)
  val W_child = not(s.child)
  val W_taskStart = s.taskSt == "none"
  val W_busy = not(s.busy)
  val W_sched = s.schedSt == "none"
  val W_running = s.taskSt != "running"
  val W_orphan = s.taskSt != "orphan"
  val W_taskLost = s.taskSt != "lost"
  val W_taskDone = s.taskSt != "done"
  val W_fired = s.schedSt != "fired"
  val W_pruneDone = s.pruneSt != "done"
  val W_moved = s.bDaemons == 0
  val W_closedChild = not(s.closed and s.childWant)
  val W_wireUsed = not(s.wire.length() >= 2)
  val W_badGrant = not(s.gVal == 0 and s.busy)
  val W_watchFailed = s.watchSaid != "failed"
  val W_watchDeadline = s.watchSaid != "deadline"
  val W_tuiView = not(after and s.tuiShown > 3 and not(s.hubUp))

  val Safety = CopyFromHome and NoDupRows and AtMostOnceToModel and NeverRefused and DraftOnlyOnAccept and StatusTruthful
               and DisplayNoHole and SingleDaemon and NoKillMidTool and StartOnlyLeased and NoWrongModelTurn and NoBootRefusal
               and NoUnauthorizedRun and NoLiliForDeclared and OneInstallEach and OneMergeEach and OneLive and GrantWithinWanted
               and GrantNoLapse and CrashLoopBounded and OnceEach and CopyIsPrefix and NotSentMeansNotSent and NoWriteOutsideGrant
               and GrantAppliedByNextCall and ChildStopsFirst and OneHome and OneRunEach and TuiNoHole
               and StaleCardNeverBlocks and NoFalseDone
  val Liveness = CopyConverges and DisplayCurrent and SendsDelivered and PageSaysDelivered and CfgConverges and OneRelease
                 and GrantConverges and SessionRuns and LandsRecorded and NoLostLand and RequestsResolve and ManagerSeesOutcome
                 and CardResolves and TuiWorks and CloseStopsAll and QuarantineCleared and ChildRuns and TaskResolves
                 and ScheduleFires and PruneDone and MovedRuns and TuiCurrent and WatchResolves
  val All = Safety and Liveness
}
