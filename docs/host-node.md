# Local host node (on-demand, opt-in)

The host node is a second, small polianka node on this machine that runs pjcode topics for folders the live node
does not already own. It is the same release as the live node, started as an **edge only** node
(`POLIANKA_HOST_NODE=1`, `POLIANKA_ROLE=edge`) that connects out to the hub's `/ws/edge` like a remote edge.
The hub (core) keeps the topic rows; the host node runs the managers and the jcodes, which link to it over the
host socket (`$XDG_RUNTIME_DIR/polianka-host.sock`, else `/tmp/polianka-host-<uid>/host.sock`).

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
  (default 60 s, after a 120 s boot grace). The next pjcode starts it again.

## Turning it on and off

Run these from the polianka-elixir checkout on the machine that runs the live node. Read the script before you run it.

1. `scripts/host-node-enable.sh check` (the default, read-only). It exits 1 when a jcode process runs for your user,
   or when the hub is not ready (see prerequisites). Otherwise it prints the state and exactly what enable would do.
2. `scripts/host-node-enable.sh enable`. It runs check first, then writes `~/.config/polianka/host-node.env` (mode 0600:
   `POLIANKA_CORE_URL` on the live port, `POLIANKA_EDGE_TOKEN_FILE` pointing at the token file), runs
   `bin/polianka-host ensure`, restarts the live node with `scripts/restart.sh`, and checks health before and after.
   Then it waits up to 60 s for the core to see this machine's edge (`<hostname -s>-host`) as up. If the restart or
   the edge check fails, the env file is kept and the script exits 1: run rollback.
3. `scripts/host-node-enable.sh rollback`. It removes the env file, stops the host node, restarts the live node and
   checks health. Safe to run twice.

`scripts/restart.sh` with no argument deploys main first when main differs from the running release, so enable can
also deploy. Live-node restarts get a heads-up first.

Prerequisites (check refuses until both hold):

- The live unit has `Environment=POLIANKA_REMOTE_EDGES=1`, added in a drop-in under
  `~/.config/systemd/user/polianka-elixir.service.d/` followed by a live restart. Without it the live node does not
  serve `/ws/edge` next to its local edge (`lib/polianka_web/edge_socket.ex:32-33`).
- A host token saved at `~/.config/polianka/host-node.token` (mode 0600), paired with the alias
  `<hostname -s>-host`: run the pairing flow (`POST /api/pair/start`, approve at `/pair/<code>`, the poll returns the
  token), or add it to the hosts table.

Turning it off also leaves the hub prerequisites in place. Revoke the host token and unset `POLIANKA_REMOTE_EDGES`
at a later planned restart, only if no other remote edge uses them.

Scripts and test seams: `POLIANKA_HOST_JCODE_MATCH` (regex for jcode processes), `POLIANKA_HOST_RESTART` (restart
command). Use them on a throwaway core only, never for the live node.

Other overrides for `bin/polianka-host` and tests: `XDG_CONFIG_HOME` / `XDG_STATE_HOME` / `XDG_RUNTIME_DIR` (file,
data, socket and lock paths), `POLIANKA_RELEASE` (release script), `POLIANKA_HOST_WAIT` (start wait, 30 s),
`POLIANKA_HOST_RPC_TIMEOUT` (15 s).

## What stays on the live node

Every topic the live node already owns (`topic owner` says `live`, including "several topics" for a folder) keeps
running there and is opened, attached and closed there as before. Nothing is moved to the host node; moving topics
(`EdgeLink.Core.transfer/2`) is later work. New topics for other folders go to the host node only while the env file
exists.
