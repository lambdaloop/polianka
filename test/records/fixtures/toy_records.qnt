// Toy records model for the trace replay driver (test/support/quint_replay.ex).
//
// One wanted record (decider "lili", owner "node:t1") with its seen half, and one request (sender "lili",
// owner "session:a") whose parent is the wanted record. The actions are the store ops the full model
// (dev/sessions/records-build/quint/recs.qnt) is built from: want, see, request, advance, end.
//
// Regenerate the fixture trace:
//   quint run --mbt --max-steps=10 --max-samples=1 --seed=7 \
//     --out-itf=test/records/fixtures/toy_records.itf.json test/records/fixtures/toy_records.qnt
module toy_records {
  var wantV: int        // wanted version (0 = no record yet)
  var seenV: int        // seen_version (-1 = no seen record yet)
  var ending: bool      // wanted state is "ending"
  var req: str          // request state: "none" (not sent), new, running, done, cancelled

  pure val FINAL = Set("done", "cancelled")

  action init = all { wantV' = 0, seenV' = -1, ending' = false, req' = "none" }

  action decide = all { not(ending), wantV < 3, wantV' = wantV + 1, seenV' = seenV, ending' = ending, req' = req }
  action observe = all { wantV > 0, seenV < wantV, seenV' = wantV, wantV' = wantV, ending' = ending, req' = req }
  action send = all { wantV > 0, req == "none", req' = if (ending) "cancelled" else "new",
                      wantV' = wantV, seenV' = seenV, ending' = ending }
  action start = all { req == "new", req' = "running", wantV' = wantV, seenV' = seenV, ending' = ending }
  action complete = all { req == "running", req' = "done", wantV' = wantV, seenV' = seenV, ending' = ending }
  action close = all { wantV > 0, not(ending), ending' = true, wantV' = wantV + 1, seenV' = seenV,
                       req' = if (req == "new" or req == "running") "cancelled" else req }

  action step = any { decide, observe, send, start, complete, close }

  val SeenNotAhead = seenV <= wantV
}
