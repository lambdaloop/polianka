// Live switch-over of one kind of traffic (for example messages) from today's push path
// (outbox, retry until acked) to the records path (receiver pulls the sender's log by cursor).
// No drain and no freeze in the proposed design. Ablations show which migration rule is needed.
module migrate {
  // ---- flags (rewritten per design by run_migrate.py) ----
  pure val SHARED_IDS = true      // both paths use the same ids and one delivered set (no second id space)
  pure val BACKFILL = true        // on switch the new cursor starts at the oldest undelivered row, not at the end
  pure val DERIVED_OUTBOX = true  // on rollback the old outbox is rebuilt from the log minus delivered
  pure val CAP_CHECK = true       // switch only when the receiver says it can read records
  pure val IN_PROCESS = true      // the owning process fills the new records itself (no outside script holding the store lock)
  pure val WINDOW = false         // big-bang window: freeze sends, drain the old path, then switch
  // ---- end flags ----

  pure val N = 4      // messages
  pure val T1 = 24    // chaos steps
  pure val T2 = 60    // by then every message must be delivered
  pure val IDS = 1.to(N)

  var log: int                 // rows 1..log exist in the sender's store
  var mode: str                // "old" | "switching" | "new"
  var outbox: Set[int]         // old path: ids the sender still retries
  var wire: Set[int]           // old path: pushes in flight
  var dOld: Set[int]           // delivered set the old receiver keeps
  var dNew: Set[int]           // delivered set the records path keeps
  var eff: int -> int          // how often each message reached the session
  var cursor: int              // records path: last row read
  var recvCap: bool            // receiver build can read records
  var refused: int             // sends refused (freeze)
  var flips: int
  var lockHeld: bool           // an outside backfill process holds the store's write lock
  var clock: int

  def seenOld(i) = if (SHARED_IDS) dOld.union(dNew).contains(i) else dOld.contains(i)
  def seenNew(i) = if (SHARED_IDS) dOld.union(dNew).contains(i) else dNew.contains(i)
  def undelivered = IDS.filter(i => i <= log and not(dOld.union(dNew).contains(i)))
  def minOf(s) = s.fold(N + 1, (a, b) => if (b < a) b else a)

  action init = all {
    log' = 0, mode' = "old", outbox' = Set(), wire' = Set(), dOld' = Set(), dNew' = Set(),
    eff' = IDS.mapBy(_ => 0), cursor' = 0, recvCap' = false, refused' = 0, flips' = 0, lockHeld' = false, clock' = 0,
  }

  action tick(l, m, o, w, d1, d2, e, c, rc, rf, f) = all {
    log' = l, mode' = m, outbox' = o, wire' = w, dOld' = d1, dNew' = d2, eff' = e,
    cursor' = c, recvCap' = rc, refused' = rf, flips' = f, lockHeld' = lockHeld, clock' = clock + 1,
  }
  action keep = tick(log, mode, outbox, wire, dOld, dNew, eff, cursor, recvCap, refused, flips)

  action send =
    if (log >= N) keep
    else if (mode == "switching" or lockHeld) tick(log, mode, outbox, wire, dOld, dNew, eff, cursor, recvCap, refused + 1, flips)
    else if (mode == "old") tick(log + 1, mode, outbox.union(Set(log + 1)), wire, dOld, dNew, eff, cursor, recvCap, refused, flips)
    else tick(log + 1, mode, outbox, wire, dOld, dNew, eff, cursor, recvCap, refused, flips)

  action push(i) = tick(log, mode, outbox, wire.union(Set(i)), dOld, dNew, eff, cursor, recvCap, refused, flips)

  // old receiver: deliver unless already seen, then ack (sender drops it from the outbox)
  action recvOld(i) =
    if (seenOld(i)) tick(log, mode, outbox.exclude(Set(i)), wire.exclude(Set(i)), dOld, dNew, eff, cursor, recvCap, refused, flips)
    else tick(log, mode, outbox.exclude(Set(i)), wire.exclude(Set(i)), dOld.union(Set(i)), dNew,
              eff.set(i, eff.get(i) + 1), cursor, recvCap, refused, flips)

  action drop(i) = tick(log, mode, outbox, wire.exclude(Set(i)), dOld, dNew, eff, cursor, recvCap, refused, flips)

  // records path: read the next row after the cursor
  action pull = {
    val i = cursor + 1
    if (mode != "new" or not(recvCap) or i > log) keep
    else if (seenNew(i)) tick(log, mode, outbox, wire, dOld, dNew, eff, i, recvCap, refused, flips)
    else tick(log, mode, outbox, wire, dOld, dNew.union(Set(i)), eff.set(i, eff.get(i) + 1), i, recvCap, refused, flips)
  }

  def startCursor = if (BACKFILL) (if (undelivered == Set()) log else minOf(undelivered) - 1) else log

  action switchNew =
    if (mode != "old" or flips >= 3 or (CAP_CHECK and not(recvCap))) keep
    else if (WINDOW) tick(log, "switching", outbox, wire, dOld, dNew, eff, cursor, recvCap, refused, flips + 1)
    else tick(log, "new", Set(), wire, dOld, dNew, eff, startCursor, recvCap, refused, flips + 1)

  // window design: once the old path is drained, flip
  action finishWindow =
    if (mode == "switching" and outbox == Set() and wire == Set())
      tick(log, "new", Set(), wire, dOld, dNew, eff, log, recvCap, refused, flips)
    else keep

  action rollback =
    if (mode != "new" or flips >= 3) keep
    else tick(log, "old", if (DERIVED_OUTBOX) undelivered else Set(), wire, dOld, dNew, eff, cursor, recvCap, refused, flips + 1)

  // outside backfill: takes the store lock while it copies, released later (a stray process may keep it)
  action outsideBackfill = all { not(IN_PROCESS), mode == "new", not(lockHeld),
    log' = log, mode' = mode, outbox' = outbox, wire' = wire, dOld' = dOld, dNew' = dNew, eff' = eff,
    cursor' = cursor, recvCap' = recvCap, refused' = refused, flips' = flips, lockHeld' = true, clock' = clock + 1 }
  action releaseLock = all { lockHeld,
    log' = log, mode' = mode, outbox' = outbox, wire' = wire, dOld' = dOld, dNew' = dNew, eff' = eff,
    cursor' = cursor, recvCap' = recvCap, refused' = refused, flips' = flips, lockHeld' = false, clock' = clock + 1 }

  action upgrade = tick(log, mode, outbox, wire, dOld, dNew, eff, cursor, true, refused, flips)

  action chaos = any {
    send,
    nondet i = oneOf(IDS) all { outbox.contains(i), push(i) },
    nondet i = oneOf(IDS) all { wire.contains(i), recvOld(i) },
    nondet i = oneOf(IDS) all { wire.contains(i), drop(i) },
    pull,
    switchNew,
    finishWindow,
    rollback,
    upgrade,
    outsideBackfill,
    releaseLock,
  }

  // after the chaos phase: no faults, no flips, the receiver build stays as it is
  action drain =
    if (mode == "switching") (if (outbox == Set() and wire == Set()) finishWindow
                              else if (wire != Set()) recvOld(minOf(wire))
                              else push(minOf(outbox)))
    else if (mode == "old" and wire != Set()) recvOld(minOf(wire))
    else if (mode == "old" and outbox != Set()) push(minOf(outbox))
    else if (mode == "new") pull
    else keep

  action step = if (clock < T1) chaos else drain

  // ---- properties ----
  val NoDuplicate = IDS.forall(i => eff.get(i) <= 1)
  val NeverRefused = refused == 0
  val AllDelivered = clock >= T2 implies IDS.forall(i => i <= log implies eff.get(i) == 1)
  // witnesses
  val W_switched = mode == "new" and log >= 2
  val W_rolledBack = flips >= 2 and mode == "old"
}
