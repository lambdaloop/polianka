# If supervised jcode fails: how to get back to a working jcode

Since 2026-12-02 jcode runs its server under the jcode Elixir supervisor by default. The supervisor is installed next to
each jcode build as `~/.jcode/builds/versions/<version>/jcode-supervisor/`. If that directory is there, jcode starts its
server under it. If it isn't, jcode runs plain, the way it did before. Plain jcode keeps background tasks and reload, so
every fix below gets you back to a working jcode without losing features.

## 1. Fastest fix: turn the supervisor off (about 1 minute, no rebuild)

Pick the case that matches:

**One terminal or one jcode you start yourself.** Start it with the supervisor off:

    JCODE_NO_SUPERVISOR=1 jcode

If a server is already running, it stays supervised until it stops. Stop it first with `jcode server stop` or by
closing every window. Any value of `JCODE_NO_SUPERVISOR` turns supervision off.

**Every jcode on this machine, including the ones the hub starts.** The hub removes inherited `JCODE_*` variables when
it launches jcode, so the environment variable doesn't reach those sessions. Hide the supervisor instead:

    V=$(cat ~/.jcode/builds/current-version)
    mv ~/.jcode/builds/versions/$V/jcode-supervisor ~/.jcode/builds/versions/$V/jcode-supervisor.off

Then restart the jcode servers. For hub sessions, the manager runs its usual restart of the jcode hosts. To undo, move
the directory back. Nothing is deleted. (If `JCODE_SUPERVISOR_BIN` is set somewhere, it overrides this; unset it.)

## 2. Make the fix stick across deploys

A deploy installs the supervisor again. To deploy without it:

    JCODE_SUPERVISOR_INSTALL=0 bash /groups/karashchuk/home/karashchukl/projects/pi/polianka-elixir/scripts/deploy-jcode.sh \
        /groups/karashchuk/home/karashchukl/projects/pi/polianka-elixir/jcode <sha>

This deploy removes any supervisor left in that version's directory. The manager's normal deploy action keeps installing
it, so ask the manager to deploy with `JCODE_SUPERVISOR_INSTALL=0` until the problem is fixed.

## 3. Go back to an earlier jcode build

The deploy action has a "previous" step: `deploy-jcode.sh <repo> --current` prints the installed version, and older
builds stay in `~/.jcode/builds/versions/`. To point `current` back at an older build by hand:

    ln -sfn ~/.jcode/builds/versions/<old>/jcode ~/.jcode/builds/current/jcode
    echo <old> > ~/.jcode/builds/current-version

Builds from before the switch have no `jcode-supervisor/` directory, so they always run plain.

## 4. Revert the code (last resort)

Each step landed on polianka-elixir `main` as the commits listed (revert all of a step's commits, newest first, then
redeploy):

| Step | What it added | Commit on main |
|---|---|---|
| default install | supervisor installed by default | (the commit that added this file) |
| 7b | local host node (off unless `POLIANKA_HOST_NODE` is set) | aad0ced7, 739bcaad |
| 8e | reload marker handover | 676655c2 |
| 8c | schedules fire from Elixir | 7598e7a337 |
| 8b | wakes held across reload | b5d5e8fe |
| 8a | swarm workers in the work group | 73bb9df2 |
| 7 | host link (off unless `host_link` is set) | 72ff1cd1, 171bc859 |
| 6 | background commands under Elixir | 5589d88f7f |
| 5 | Elixir as process parent and reload | 9600a43b, d7672209 |

Reverting only the default-install commit is enough to go back to opt-in. Steps 5 to 8e only act when the supervisor is
running; 7 and 7b also need their own switch (`host_link`, `POLIANKA_HOST_NODE`).

## Leftover processes

A supervised jcode is one `beam.smp` process (the supervisor VM) with `jcode serve` under it. Background commands run in
their own process groups under the VM. To find leftovers:

    pgrep -af JcodeSupervisor.main    # supervisor VMs
    pgrep -af 'jcode serve'           # Rust servers

Killing the VM is safe. Rust sees its socket close and exits, and each background command's wrapper kills its own
process group within about 2 seconds. Stale socket directories (`$XDG_RUNTIME_DIR/jcode-<id>/`) are harmless and are
replaced on the next start.

## Where to look

| What | Where |
|---|---|
| Rust server log | `~/.jcode/logs/*.log` (search for "supervisor") |
| Supervisor output when startup fails | printed by `jcode` itself: "Supervised server exited before becoming ready (status: ...)" plus the supervisor's stderr, or "Timed out waiting for supervised server ... after 20s" |
| Hub-launched jcode output | `<run dir>/bridge.log` |
| Failed reload | `jcode.reload` in `$JCODE_RUNTIME_DIR`, else `$XDG_RUNTIME_DIR` (phase `failed`, `detail` gives the reason) |
| Undelivered task results and schedules | `$JCODE_HOME/supervisor/outbox.jsonl`, `outbox.held.json` (`~/.jcode` for your own jcode; hub sessions have their own `JCODE_HOME`) |
| Supervisor socket | `$XDG_RUNTIME_DIR/jcode-<server id>/supervisor.sock` |

## Known failure shapes

| Symptom | Likely cause | Fix |
|---|---|---|
| `jcode` says the supervised server exited before becoming ready, or timed out after 20 s | supervisor release broken on this machine (for example a missing system library) | section 1, then report the text |
| Every session ends at reload | new build exits before its hello, so the supervisor stops everything (by design) | check `jcode.reload` detail, then fix the build or go back with section 3 |
| A background task's wake never arrives | it is held until the session reopens (expires after 24 h, `JCODE_SUPERVISOR_HOLD_MS`) | open the session, or check `outbox.held.json` |
| Server killed with no reason under load | 3 missed health pings (10 s each) | raise `JCODE_SUPERVISOR_MISSED_PINGS` / `JCODE_SUPERVISOR_HEARTBEAT_MS`, then report it |

## Checking that it works again

The real-release checks live in `projects/pi/jcode/dev/sessions/jcode-elixir-build/` (outside this repo) (`step5_release_checks.py` through
`step8e_release_checks.py`). Each one takes `<jcode binary> <supervisor wrapper>` and prints PASS or FAIL per check.
