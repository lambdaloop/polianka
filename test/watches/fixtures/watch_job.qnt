// Watch slice of the records model (dev/sessions/records-build/quint/recs.qnt: jobStart, the job end step,
// canWatch/watchCheck with WATCH_RULES, faults watch_broken and job_hang) with the step names the replay maps.
//
// A session starts a job and arms a typed watch (a wanted "watch" record). The job ends clean ("ok"), ends with
// exit 0 but a traceback in its output ("marker", a wrapper that ends with echo), or exits nonzero ("exit"), or
// hangs. The agent's own check may break. The topic's node decides from the scheduler state plus a scan of the
// whole output, and a hung job is reported at its deadline: the watch always says something once the job is
// over, and says "done" only for a clean job.
//
// Regenerate the fixture traces (from the repo root, quint on PATH):
//   for s in 1 2 3 4 5 6 7 8; do quint run --mbt --max-steps=8 --max-samples=1 --seed=$s \
//     --invariant=Safe --out-itf=test/watches/fixtures/watch_job_$s.itf.json test/watches/fixtures/watch_job.qnt; done
module watch_job {
  var jobSt: str        // none, running, ended, hung
  var jobOut: str       // none, ok, marker, exit
  var watchBroken: bool // the agent's hand check is broken
  var watchSaid: str    // none, done, failed, deadline

  action init = all { jobSt' = "none", jobOut' = "none", watchBroken' = false, watchSaid' = "none" }

  action jobStart = all { jobSt == "none", jobSt' = "running", jobOut' = jobOut, watchBroken' = watchBroken,
                          watchSaid' = watchSaid }
  action jobEnd = all { jobSt == "running", nondet o = Set("ok", "marker", "exit").oneOf()
                        all { jobSt' = "ended", jobOut' = o, watchBroken' = watchBroken, watchSaid' = watchSaid } }
  action jobHang = all { jobSt == "running", jobSt' = "hung", jobOut' = jobOut, watchBroken' = watchBroken,
                         watchSaid' = watchSaid }
  action watchBreak = all { jobSt != "none", not(watchBroken), watchBroken' = true, jobSt' = jobSt,
                            jobOut' = jobOut, watchSaid' = watchSaid }
  action watchCheck = all {
    watchSaid == "none", jobSt == "ended" or jobSt == "hung",
    watchSaid' = if (jobSt == "hung") "deadline" else if (jobOut == "ok") "done" else "failed",
    jobSt' = jobSt, jobOut' = jobOut, watchBroken' = watchBroken
  }
  action idle = all { jobSt' = jobSt, jobOut' = jobOut, watchBroken' = watchBroken, watchSaid' = watchSaid }

  action step = any { jobStart, jobEnd, jobHang, watchBreak, watchCheck, idle }

  val NoFalseDone = watchSaid != "done" or jobOut == "ok"
  val Safe = NoFalseDone
}
