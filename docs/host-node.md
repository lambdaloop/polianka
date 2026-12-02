# Local host node (on-demand, opt-in)

The host node is a second, small polianka node on this machine that runs pjcode topics for folders the live node
does not already own. It is the same release as the live node, started as an **edge only** node
(`POLIANKA_HOST_NODE=1`, `POLIANKA_ROLE=edge`) that connects out to the hub's `/ws/edge` like a remote edge.
The hub (core) keeps the topic rows; the host node runs the managers and the jcodes, which link to it over the
host socket (`$XDG_RUNTIME_DIR/polianka-host.sock`, else `/tmp/polianka-host-<uid>/host.sock`).

It is **off by default**. While it is off, `bin/polianka` behaves exactly as before and makes no extra RPC.

## How it runs

- `bin/polianka-host ensure` starts it when needed and prints its node name; `stop` stops it; `status` prints
  `up <n> linked` or `down`. Two pjcodes racing start one node (`flock` on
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

## Turning it on

Hub side (the live node; needs a restart, so give the manager a heads-up first):

1. Set `remote_edges = true` (env `POLIANKA_REMOTE_EDGES=1` in the unit, or the `remote_edges` config key), so the
   live node serves `/ws/edge` next to its in-node edge.
2. Pair a host token whose alias is the host node's edge name (default `<hostname -s>-host`): run the pairing flow
   (`POST /api/pair/start`, approve at `/pair/<code>`, the poll returns the token) or add it to the hosts table.
3. Restart the live node.

Machine side:

1. Save the token to a file only you can read, e.g. `~/.config/polianka/host-node.token` (mode 0600).
2. Create `${XDG_CONFIG_HOME:-~/.config}/polianka/host-node.env` (plain `KEY=VALUE` lines, not sourced; only
   `POLIANKA_*` keys are read):

   ```
   POLIANKA_CORE_URL=ws://127.0.0.1:8452/ws/edge
   POLIANKA_EDGE_TOKEN_FILE=/home/me/.config/polianka/host-node.token
   # POLIANKA_EDGE=myhost-host        # default <hostname -s>-host, must equal the paired alias
   # POLIANKA_JCODE_BIN=/path/to/jcode # default: the live unit's
   ```

3. `bin/polianka-host ensure` once to check (`status` should say `up 0 linked`; the log is
   `~/.local/state/polianka/host-node/daemon.log`).

Overrides for scripts and tests: `XDG_CONFIG_HOME` / `XDG_STATE_HOME` / `XDG_RUNTIME_DIR` (file, data, socket and
lock paths), `POLIANKA_RELEASE` (release script),
`POLIANKA_HOST_WAIT` (start wait, 30 s), `POLIANKA_HOST_RPC_TIMEOUT` (15 s).

## Turning it off

Delete the env file. `bin/polianka` stops routing at once. Topics running on the host node close with it:
`bin/polianka-host stop` (or let it idle out). On the hub, revoke the host token and set `remote_edges` back to
false at the next planned restart if no other remote edge uses it.

## What stays on the live node

Every topic the live node already owns (`topic owner` says `live`, including "several topics" for a folder) keeps
running there and is opened, attached and closed there as before. Nothing is moved to the host node; moving topics
(`EdgeLink.Core.transfer/2`) is later work. New topics for other folders go to the host node only while the env file
exists.
