# Spike results (§12 steps 1-6), 2026-11-21

> History: measurements from the first spike. Current numbers are in `docs/architecture.md` and `docs/testing.md`.

All runs: Elixir 1.20.5 / OTP 29, private jcode daemons (JCODE_HOME per session, JCODE_TEST_SESSION=1), fake OpenAI-compatible LLM, NFS worktree. Raw JSON and logs in var/spike/.

| Step | Check | Result |
|---|---|---|
| 1 isolation | session A frozen 60 s; B gate p99 (plain / tracked edit on NFS) | PASS 0.08 ms / 122.8 ms (<50 / <150) |
| 2 survival | node kill -9 mid-turn, 3 min bg task | PASS reattach 41 ms (daemon reused), turn finished 14.4 s after restart, bg result arrived (wake_requested) |
| 3 hot load | guard v1 to v2 without reconnect | PASS 123 ms, same pid and socket, v2 rule applied on the next call |
| 4 two clients | 2nd harness client attached, hub message mid-turn | PASS both saw the same 126 words, follow-up queued and ran |
| 5 two machines | 200 ms RTT, 2% loss, 30 s cut | PASS guard p99 0.06 / 0.07 ms, turn done 9.9 s into the cut, exact transcript (915 = 915 chars), outbox drained 32.6 s |
| 6b daemon kill -9 | restart + resume | PASS turn reported failed once, 510 ms after kill, next turn ok |
| 6c crash loop | session with a failing daemon | PASS errored in 1.1 s, other session unaffected |
| 6d store hung 30 s | gates and turns while the writer is frozen | PASS gate p99 0.02 ms, turn 203 ms, 18/18 events stored after |
| 6e disk full | SQLITE_FULL | PASS banner shown, buffered, 21 stored after recovery |
| 6f git hung | fake git sleeps | PASS blocked after 5.0 s ("tracked-file check timed out"), other session p99 0.06 ms |
| 6g partition | = step 5 | PASS |
| 6a node kill, pending gate re-sent | | PARTIAL: reattach 41 ms; a gate pending at the kill is lost until jcode §5.3.1 (owner token + grace) lands |

## Findings that change the build
1. jcode ends a turn when its client disconnects unless the client name is jcode-ios/jcode-android (translate.rs L607-614). Lane J: an explicit `continue_on_disconnect` request field.
2. After reattach mid-turn, configure_tools fails "Session is busy" (sdk.rs owner check). The spike re-sends tools after turn_done. §5.3.1 owner token removes this.
3. The bridge holds one pending message (translate.rs L666-691): a mid-turn send_message is lost. Session.Server must queue follow-ups (done in spike).
4. jcode auto-backgrounds a tool after 3 s INCLUDING the gate wait, so the git/gate timeout must stay under 3 s, or jcode must exclude gate time.
5. bg completion reaches a client only as wake_requested in JCODE_WAKE_MODE=external.
6. The jcode server is not in the bridge's process group: kill by JCODE_RUNTIME_DIR in /proc/*/environ, or the old server keeps the socket lock.
7. Core dedupe must be one writer: concurrent flushes after a partition duplicated events 4x in run 1.

Throwaway check: a session land of a one-line doc change, run through the session commit gate.
