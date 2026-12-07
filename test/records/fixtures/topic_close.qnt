// Topic close (lane H): topic_move.qnt plus close_topic and the reopen on attach (HomeRec.close/3, open/3).
// Model check only:  quint run --max-samples=2000 --invariants OneHome GateHolds ClosedStops topic_close.qnt
// Topic move (lane H): one topic_home record, two machines a and b, a hub that moves the home and may cancel.
// The node pass mirrors Polianka.TopicLink.HomeRec.decide/3; `start` is a daemon start through the gate
// (HomeRec.may_start?/2); `crash` is a session dying. test/records/topic_move_replay_test.exs replays the traces.
//
// Regenerate the fixture (env as in dev/sessions/records-build/quint/run_recs.py):
//   quint run --mbt --max-steps=40 --max-samples=1 --seed=7 --invariants OneHome GateHolds \
//     --out-itf=topic_move.itf.json topic_move.qnt
module topic_close {
  pure val HOSTS = Set("a", "b")

  var wantV: int
  var home: str
  var from: str
  var seenV: int        // -1: no seen half yet
  var seenSt: str       // "none" | "running" | "released" | "pending"
  var seenHost: str
  var seenStop: int     // the version a pending stop was started for, -1 if none
  var running: str -> bool
  var moving: bool
  var isOpen: bool

  pure def other(h: str): str = if (h == "a") "b" else "a"

  def seenAt(st: str, h: str): bool = seenV == wantV and seenSt == st and seenHost == h
  def reopened(h: str): bool = from == "" and Set("closed", "running").contains(seenSt) and seenHost == h
  def gate(h: str): bool = isOpen and home == h and (seenAt("running", h) or reopened(h))
  def wrote(h: str): bool = seenAt("running", h) or seenAt("closed", h) or seenAt("pending", h)
  def ready(h: str): bool = from == "" or from == h or seenAt("released", from) or wrote(h)

  action see(v: int, st: str, h: str, stop: int): bool = all {
    seenV' = v, seenSt' = st, seenHost' = h, seenStop' = stop
  }
  action keepSeen: bool = all { seenV' = seenV, seenSt' = seenSt, seenHost' = seenHost, seenStop' = seenStop }
  action keepWant: bool = all { wantV' = wantV, home' = home, from' = from, moving' = moving, isOpen' = isOpen }

  action init = all {
    wantV' = 1, home' = "a", from' = "", moving' = false, isOpen' = true,
    seenV' = -1, seenSt' = "none", seenHost' = "", seenStop' = -1,
    running' = HOSTS.mapBy(_ => false),
  }

  // one reconciler pass on machine h (HomeRec.decide plus Reconciler.write_result)
  action pass(h: str): bool = {
    val idle = not(running.get(h))
    all {
      keepWant,
      if (home == h) {
        if (not(ready(h))) all { keepSeen, running' = running }
        else if (not(isOpen)) {
          if (seenAt("closed", h)) all { keepSeen, running' = running }
          else if (idle) all { see(wantV, "closed", h, -1), running' = running }
          else all { see(if (seenV < 0) 0 else seenV, "pending", h, wantV), running' = running.set(h, false) }
        }
        else if (not(seenAt("running", h))) all { see(wantV, "running", h, -1), running' = running }
        else all { keepSeen, running' = running }
      } else if (from == h) {
        if (seenAt("released", h) or wrote(home)) all { keepSeen, running' = running }
        else if (idle) all { see(wantV, "released", h, -1), running' = running }
        // the stop: the sessions go down, the pending seen keeps the last seen version
        else all { see(if (seenV < 0) 0 else seenV, "pending", h, wantV), running' = running.set(h, false) }
      } else all { keepSeen, running' = running.set(h, false) },
    }
  }

  action start(h: str): bool = all {
    gate(h), not(running.get(h)),
    running' = running.set(h, true), keepSeen, keepWant,
  }

  action crash(h: str): bool = all {
    running.get(h),
    running' = running.set(h, false), keepSeen, keepWant,
  }

  // the hub: MoveRec writes the next home (request accepted, want written)
  action move = all {
    not(moving), isOpen, seenAt("running", home),
    wantV' = wantV + 1, from' = home, home' = other(home), moving' = true, isOpen' = isOpen,
    keepSeen, running' = running,
  }

  // the move is done once the new home runs it at the version
  action done = all {
    moving, seenAt("running", home),
    moving' = false, wantV' = wantV, home' = home, from' = from, isOpen' = isOpen,
    keepSeen, running' = running,
  }

  // MoveRec.cancel_move before the new home started: the home goes back
  action cancel = all {
    moving, not(seenAt("running", home)),
    wantV' = wantV + 1, home' = from, from' = home, moving' = false, isOpen' = isOpen,
    keepSeen, running' = running,
  }

  // close_topic: a new version, the move fails, `from` dropped once the home passed its handoff
  action close = all {
    isOpen,
    wantV' = wantV + 1, isOpen' = false, moving' = false, home' = home,
    from' = if (seenAt("running", home)) "" else from,
    keepSeen, running' = running,
  }

  // the next attach reopens
  action reopen = all {
    not(isOpen),
    wantV' = wantV + 1, isOpen' = true, moving' = false, home' = home,
    from' = if (seenAt("running", home) or seenAt("closed", home)) "" else from,
    keepSeen, running' = running,
  }

  action step = any {
    nondet h = oneOf(HOSTS)
    any { pass(h), start(h), crash(h) },
    move, done, cancel, close, reopen,
  }

  val OneHome = not(running.get("a") and running.get("b"))
  // a closed topic never starts anywhere, and once the home wrote "closed" nothing runs
  val ClosedStops = not(isOpen) implies (HOSTS.forall(h => not(gate(h))) and
    (seenAt("closed", home) implies HOSTS.forall(h => not(running.get(h)))))
  val GateHolds = HOSTS.forall(h => running.get(h) implies home == h or from == h)
}
