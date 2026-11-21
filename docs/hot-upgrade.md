# Hot upgrade policy (spec §8, review S5)

Two paths, chosen per module:

| Change | Path | Why |
|---|---|---|
| Pure modules: `Polianka.Guard`, `Polianka.Protocol.Upcast`, protocol codecs, LiveView render code | hot load (`:code.load_binary` over the deploy rpc), no restart | no process state; spike step 3 loaded a new guard rule into a live session in 123 ms, with no reconnect |
| Anything stateful (`Session.Server`, `Topic.Server`, `EventStore`, `Edge.Link`, supervisors) | node restart | jcode daemons are detached (setsid, `KillMode=process`) and the session reattaches to the same daemon (spike step 2: 41 ms, turn kept running) |

No appup/relup. `mix release` ships none, and keeping appups correct for every
state-shape change costs more than a node restart that aborts no turn.

Rules the code follows anyway, so an accidental hot load of a stateful module fails safe:

- Process state is a struct with defaults and a `vsn` field. `code_change/3` upgrades
  older shapes. No `%{st | new_key: v}` on keys that an older state might lack.
- Callers of a pure module handle unknown return shapes: `Session.Server` wraps
  `Guard.decide/4` in `try`, and any result other than `:allow`, `{:block, _}` or
  `{:check_tracked, _}` becomes `{:block, "guard error"}` (fail closed).
- Tasks started by a session run under `Polianka.Tasks` (`async_nolink`) with a timeout
  shorter than jcode's 3 s auto-background, so a purge two loads later only kills
  tasks that are already past their deadline.

Tests (phase 2): a hot load of a new Guard rule mid-turn (exists: spike step 3); a
Session.Server state-shape change through `:sys.change_code` mid-turn keeps the turn
and the outbox; a Guard that returns an unknown tuple blocks the call and the session
stays up.
