// Topic move (lane H): one topic_home record, two machines a and b, a hub that moves the home and may cancel.
// The node pass mirrors Polianka.TopicLink.HomeRec.decide/3; `start` is a daemon start through the gate
// (HomeRec.may_start?/2); `crash` is a session dying. test/records/topic_move_replay_test.exs replays the traces.
//
// Regenerate the fixture (env as in dev/sessions/records-build/quint/run_recs.py):
//   quint run --mbt --max-steps=40 --max-samples=1 --seed=7 --invariants OneHome GateHolds \
//     --out-itf=topic_move.itf.json topic_move.qnt
module topic_move {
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

  pure def other(h: str): str = if (h == "a") "b" else "a"

  def seenAt(st: str, h: str): bool = seenV == wantV and seenSt == st and seenHost == h
  def gate(h: str): bool = home == h and seenAt("running", h)
  def ready(h: str): bool = from == "" or from == h or seenAt("released", from) or seenAt("running", h)

  action see(v: int, st: str, h: str, stop: int): bool = all {
    seenV' = v, seenSt' = st, seenHost' = h, seenStop' = stop
  }
  action keepSeen: bool = all { seenV' = seenV, seenSt' = seenSt, seenHost' = seenHost, seenStop' = seenStop }
  action keepWant: bool = all { wantV' = wantV, home' = home, from' = from, moving' = moving }

  action init = all {
    wantV' = 1, home' = "a", from' = "", moving' = false,
    seenV' = -1, seenSt' = "none", seenHost' = "", seenStop' = -1,
    running' = HOSTS.mapBy(_ => false),
  }

  // one reconciler pass on machine h (HomeRec.decide plus Reconciler.write_result)
  action pass(h: str): bool = {
    val idle = not(running.get(h))
    all {
      keepWant,
      if (home == h) {
        if (ready(h) and not(seenAt("running", h))) all { see(wantV, "running", h, -1), running' = running }
        else all { keepSeen, running' = running }
      } else if (from == h) {
        if (seenAt("released", h) or seenAt("running", home)) all { keepSeen, running' = running }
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
    not(moving), seenAt("running", home),
    wantV' = wantV + 1, from' = home, home' = other(home), moving' = true,
    keepSeen, running' = running,
  }

  // the move is done once the new home runs it at the version
  action done = all {
    moving, seenAt("running", home),
    moving' = false, wantV' = wantV, home' = home, from' = from,
    keepSeen, running' = running,
  }

  // MoveRec.cancel_move before the new home started: the home goes back
  action cancel = all {
    moving, not(seenAt("running", home)),
    wantV' = wantV + 1, home' = from, from' = home, moving' = false,
    keepSeen, running' = running,
  }

  action step = any {
    nondet h = oneOf(HOSTS)
    any { pass(h), start(h), crash(h) },
    move, done, cancel,
  }

  val OneHome = not(running.get("a") and running.get("b"))
  val GateHolds = HOSTS.forall(h => running.get(h) implies home == h or from == h)
}
