# Local host node (on-demand, opt-in)

The host node is a second, small polianka node on this machine that runs pjcode topics for folders the live node
does not already own. It is the same release as the live node, started as an **edge only** node
(`POLIANKA_HOST_NODE=1`, `POLIANKA_ROLE=edge`) that connects out to the hub's `/ws/edge` like a remote edge.
The hub (core) keeps the topic rows; the host node runs the managers and the jcodes, which link to it over the
host socket (`$XDG_RUNTIME_DIR/polianka-host.sock`, else `/tmp/polianka-host-<uid>/host.sock`).

**Status (architecture B5, decision D7): the host node stays off and its route is deleted.** `bin/polianka` no longer
asks `polianka-host` anything, even when `host-node.env` exists; topics on this machine move to topic nodes
(docs/topic-node.md). `bin/polianka-host`, `scripts/host-node-enable.sh` and `lib/polianka/host*.ex` are removed in B10.

It is **off by default**. While it is off, `bin/polianka` behaves exactly as before and makes no extra RPC.

## How it runs

- `bin/polianka-host ensure` starts it when needed and prints its node name; `stop` stops it; `status` prints
  `up <n> linked` or `down` (n counts jcode runs linked to the node, not the core link). Two pjcodes racing start one node (`flock` on
  `$XDG_RUNTIME_DIR/polianka-host.lock`, else `/tmp/polianka-host-<uid>.lock`).
- Node name `polianka-host-<uid>@127.0.0.1`, so it never clashes with the live node (`polianka@127.0.0.1`). Its own
  data dir `${XDG_STATE_HOME:-~/.local/state}/polianka/host-node` (cookie `cookie` 0600, created once; `edge.db`,
  cache, exports, worktrees, `daemon.log` all under it).
- `bin/polianka topic open|attach|close` (and bare `topic [slug]`, so `bin/pjcode` and `bin/polianka-leave` too)
  first ask the live node `topic owner [slug]`. `live` (or any error of the live node) → the live node as before.
  `none` → `polianka-host ensure`, then the same command goes to the host node. If the host node does not start, the
  command falls back to the live node with a warning. `topic list` prints the live list plus the host list when the
  host node is up (it never starts it).
- The host node stops itself when no jcode is linked and none of its sessions is live for `host_idle_ms`
  (default 60 s, after a 120 s boot grace). The next pjcode starts it again. So right after `enable` the node is up,
  and about 2 minutes later `status` says `down` while nothing uses it: that is its normal resting state, not a failure.
- jcodes of hub sessions (the live node's managers and workers, `/tmp/pe-edge/*`, `/tmp/pe-adopt/*`) belong to the
  live node, not the host node. The live node relaunches the daemon of a live session when it dies, so `pkill jcode`
  comes back. To stop them cleanly, close the topic (`bin/polianka topic close <topic id>` run from the topic's folder,
  or stop it in the web UI); the hub then reaps its jcode and keeps it down. `enable` does this for every open topic.

## Turning it on and off

Run these from the polianka-elixir checkout on the machine that runs the live node. Read the script before you run it.

1. `scripts/host-node-enable.sh check` (the default, read-only). It prints the state of the drop-in, the env file and
   the core's view of this machine's edge (`<hostname -s>-host`), the open topics (folder and session count), the jcode
   TUIs attached, the jcode processes for your user, and exactly what enable would close and do. It exits 1 only when
   enable would refuse: the host token is missing, the script runs inside a jcode session, or a jcode TUI is attached to
   a topic. Running jcodes without an attached TUI do not make it exit 1.
2. Exit the jcode TUI on each open topic first, in its terminal. Enable refuses while a TUI is attached and closes
   nothing. A TUI renews its topic's root lease every 5 s; a close clears that lease, and the next renewal starts the
   topic's manager again within about 5 s. A presence file counts as attached for 20 s after its last renewal
   (`POLIANKA_PRESENCE_TTL`).
   Then run `scripts/host-node-enable.sh enable --yes` (or `enable`, then type `close` at the prompt). Run it from your
   own shell, never from inside a jcode session: closing the topic that runs the script ends the script too, so enable
   refuses when a parent process is a jcode. Enable ends every running jcode session. They resume when their topics
   reopen, so do not open the listed topics until enable finishes. Without `--yes` or the typed word it prints the open
   topics and the jcode processes, then closes nothing. It then:
   - closes each open topic with `bin/polianka topic close <topic id>` run from the topic's folder, and waits up to
     60 s for this user's jcode processes to exit. Nothing is killed. A process still running after the wait is listed,
     and enable stops with exit 1 before it writes any file. Run enable again once it has exited;
   - if no topic is open and no jcode runs, it says so and goes on;
   - settles for 15 s (`POLIANKA_HOST_SETTLE_SECS`), then checks again that no topic is open and no TUI is attached.
     If one came back, enable stops with exit 1 before it writes any file.

   Then it:
   - writes the drop-in `~/.config/systemd/user/polianka-elixir.service.d/host-node.conf` with
     `Environment=POLIANKA_REMOTE_EDGES=1`, so the live node serves `/ws/edge` next to its local edge
     (`lib/polianka_web/edge_socket.ex:32-33`). A different file already there is backed up first; a matching one is left alone;
   - writes `~/.config/polianka/host-node.env` (mode 0600: `POLIANKA_CORE_URL` on the live port,
     `POLIANKA_EDGE_TOKEN_FILE` pointing at the token file);
   - runs `bin/polianka-host ensure`, then `systemctl --user daemon-reload`, then restarts the live node with
     `scripts/restart.sh`;
   - checks health before and after, then waits up to 60 s for the core to see this machine's edge as up, and checks
     again that no topic came back. If one did, the env file and drop-in are kept and enable exits 1: close that topic
     again, or run rollback.

   If `ensure` or the daemon-reload fails, the env file and drop-in are put back and the live node is not restarted.
   If the restart, the health check or the edge check fails afterwards, the files are kept and the script exits 1: run rollback.
3. `scripts/host-node-enable.sh rollback`. It closes no topic. It removes the env file, stops the host node, removes the drop-in this script
   wrote (a different file at that path is moved aside to `.bak.<time>`), runs daemon-reload, restarts the live node and
   checks health. `cutover.conf` and `data.conf` are not touched. Safe to run twice.

`scripts/restart.sh` with no argument deploys main first when main differs from the running release, so enable can
also deploy. Live-node restarts get a heads-up first.

Prerequisite (check refuses until it holds): a host token saved at `~/.config/polianka/host-node.token` (mode 0600),
paired with the alias `<hostname -s>-host`. Run the pairing flow (`POST /api/pair/start`, approve at `/pair/<code>`,
the poll returns the token), or add it to the hosts table.

Rollback keeps the token. Revoke it in the hosts table only when no host node will be used again.

Scripts and test seams: `POLIANKA_HOST_JCODE_MATCH` (regex for jcode processes), `POLIANKA_HOST_UNIT_DIR` (systemd user
unit dir), `POLIANKA_HOST_WAIT_SECS` (wait for the jcodes to exit, 60 s), `POLIANKA_HOST_SETTLE_SECS` (settle before the
final topic check, 15 s), `POLIANKA_PRESENCE_DIR` (TUI presence files, default `${XDG_STATE_HOME:-~/.local/state}/polianka/attached`),
`POLIANKA_PRESENCE_TTL` (a presence file older than this many seconds is gone, 20 s), `POLIANKA_HOST_CLI` (`bin/polianka`
for topic close), `POLIANKA_HOST_BIN` (`bin/polianka-host`), `POLIANKA_HOST_RESTART` (restart command),
`POLIANKA_HOST_SYSTEMCTL` (daemon-reload command). Use them on a throwaway core only, never for the live node.
`test/cli/host_node_enable_test.sh` runs the enable and check paths on a throwaway core (`POLIANKA_HOST_TEST_PORT`,
default 18452) with a temp HOME, unit dir and presence dir, a fake topic CLI, a fake release rpc and fake jcode processes
(argv0 `hne-fake-jcode-*`). Its TUI cases run the real `bin/polianka-leave` watcher. It refuses the live ports 8442 and 8452.

Other overrides for `bin/polianka-host` and tests: `XDG_CONFIG_HOME` / `XDG_STATE_HOME` / `XDG_RUNTIME_DIR` (file,
data, socket and lock paths), `POLIANKA_RELEASE` (release script), `POLIANKA_HOST_WAIT` (start wait, 30 s),
`POLIANKA_HOST_RPC_TIMEOUT` (15 s).

## What stays on the live node

Every topic the live node already owns (`topic owner` says `live`, including "several topics" for a folder) keeps
running there and is opened, attached and closed there as before. Nothing is moved to the host node; moving topics
(`EdgeLink.Core.transfer/2`) is later work. New topics for other folders go to the host node only while the env file
exists.
