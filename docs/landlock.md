# polianka-exec: kernel-enforced file and network access (Landlock)

> Landlock sandbox: `polianka-exec`, rights per path, how writes are enforced. Budget: 2400 tokens.

`priv/bin/polianka-exec` replaces the tool-call guard. It builds a Landlock
ruleset, sets `PR_SET_NO_NEW_PRIVS`, calls `landlock_restrict_self`, and then
`execvp`s the command. The command and all of its children inherit the domain
and cannot widen it.

Build: `make -C native/polianka_exec`, which writes `priv/bin/polianka-exec`.
It needs only gcc and libc. The Landlock constants are defined in the source,
so old kernel headers are fine.

```
polianka-exec [--rw P] [--nodelete P] [--ro P] [--noexec P]
  [--deny-tcp-connect PORT]... | [--net-default deny --allow-tcp-connect PORT...]
  [--scope-signals] [--scope-abstract-unix] [--no-default-ro]
  [--require-abi N] [--verbose] -- cmd args...
```

Exit codes: 126 is a sandbox setup failure (bad path, ABI too low, syscall
error). 127 means exec failed. Anything else comes from the command.

## Rights table

| right (ABI) | --rw | --nodelete | --ro | --noexec | default `/` | default `/dev` |
|---|---|---|---|---|---|---|
| execute (1) | ✓ | ✓ | ✓ | – | ✓ (*) | – |
| read_file, read_dir (1) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| write_file (1) | ✓ | ✓ | – | – | – | ✓ |
| make_reg, make_dir, make_sym, make_fifo, make_sock (1) | ✓ | ✓ | – | – | – | – |
| make_char, make_block (1) | ✓ | – | – | – | – | – |
| remove_file, remove_dir (1) | ✓ | – | – | – | – | – |
| refer, i.e. cross-dir rename/link (2) | ✓ | – | – | – | – | – |
| truncate (3) | ✓ | – | – | – | – | – |
| ioctl_dev (5) | ✓ | – | – | – | – | ✓ |

Paths that aren't listed get only the default rights. Use `--no-default-ro` to
drop the defaults, but then you have to list the libraries, interpreter and so
on yourself.

(*) **Landlock rights are additive down the tree.** A child path can't lose a
right that an ancestor grants. If any `--noexec` path is given, `/` therefore
gets read only, and polianka-exec walks the ancestors of each noexec path and
grants read+exec to every sibling subtree. Each noexec path and its ancestor
directories stay non-executable. Files created later directly inside those
ancestor directories are not executable either. The same additivity means
`--ro` under a `--rw` parent is still rw. Nest only stricter-inside-looser
in this way: give the specific path more rights than its parent, not fewer.

What `--nodelete` means in practice (the data-path profile):
- allowed: create files, dirs and symlinks, append (`>>`), write in place
  without truncation, read, list.
- denied (EACCES): `rm`, `rmdir`, `shutil.rmtree`, `> existing` and
  `open(..., 'w')` (O_TRUNC), `ftruncate`, `os.rename`/`mv` within the dir or
  out of it (a rename removes the source entry), rename over an existing file,
  and hard links into other dirs.
- Editors that save via write-temp-then-rename fail. Tools that rewrite a
  file in place without truncating it succeed.

## Network

Landlock (ABI 4+) restricts only TCP `connect`/`bind`, and only as an
allow-list. polianka-exec handles connect only. Bind, UDP and unix sockets are
not affected.
- `--net-default deny --allow-tcp-connect P...` is cheap, with one rule per port.
- `--deny-tcp-connect P...` (default allow) is emulated by allowing every
  other port, about 65k `landlock_add_rule` calls, which costs **~33 ms** per
  exec. Use the deny-default form on hot paths.

## IPC scoping (ABI 6)

`--scope-signals` stops the sandboxed processes from signalling processes
outside the domain. `--scope-abstract-unix` stops them connecting to abstract
unix sockets created outside the domain.

## ABI handling

The ABI is probed with `landlock_create_ruleset(NULL, 0, VERSION)`. Rights the
kernel doesn't know are masked off, with a stderr warning:
- ABI < 2: cross-dir rename/link is always denied.
- ABI < 3: truncate can't be restricted, so `--nodelete` can't block `> file`.
- ABI < 4: TCP rules are ignored. ABI < 5: no ioctl restriction.
  ABI < 6: scoping is ignored.
- No Landlock at all: the command runs **UNSANDBOXED**, with a warning.

`--require-abi N` fails closed (exit 126) if the kernel ABI is below N.
Deployments should pass `--require-abi 3`, or 4 when relying on the net rules
(this host is ABI 8).

## Environment

- It works inside `bwrap --unshare-user` because Landlock is unprivileged. It
  also stacks on any outer bwrap or Landlock domain, which only narrows access.
- It works on NFS: Landlock checks paths on the client VFS side, and it was
  tested on `var/ll-test`. Run the binary itself from local disk: exec'ing it
  from NFS costs ~8 ms.

## Overhead

Measured as fork+exec of `/bin/true` against the bare `/bin/true` baseline,
binary on ext4:

| profile | overhead |
|---|---|
| default + `--nodelete`/`--rw` paths | ~0.2 ms |
| `--noexec` on an NFS path (readdir carving) | ~8.6 ms |
| `--deny-tcp-connect` (65k port rules) | ~33 ms |
| binary itself stored on NFS | +~8 ms |

## Known gaps

- **In-place writes without truncation** are allowed under `--nodelete`. A
  process can overwrite the bytes of an existing file (`open(O_WRONLY)`
  without O_TRUNC, `r+`, `dd conv=notrunc`), or zero it out byte by byte. Only
  the size can't shrink. Real immutability needs `chattr +a` or snapshots.
- **mmap**: a file opened for writing can be modified through `mmap(MAP_SHARED)`.
  Landlock checks at open time, not per page. Files that were already open
  before restrict_self keep their access.
- File descriptors inherited from the parent bypass the rules, so close what
  you don't want passed in.
- Fd-passing over unix sockets bypasses path checks. Without
  `--scope-abstract-unix`, abstract sockets reach outside the domain.
- Only TCP is restricted. UDP, raw sockets and unix sockets are not.
- Exec carving lists the noexec ancestors at launch. Entries created later
  directly in those ancestor dirs get read only.
- `/proc` and `/sys` are readable through the default `/` rule.
- chmod, chown, utime and xattr changes are not Landlock rights, so they are
  allowed wherever the inode can be reached.

## Hub secrets and the Erlang distribution (audit R1)

Decision: **masking plus a Landlock TCP deny is enough; distribution stays on
TCP loopback** (no TLS dist, no `RELEASE_DISTRIBUTION=none`), so
`hot-reload.sh` and `restart.sh` keep using `bin/polianka rpc` from outside
any sandbox unchanged. Erlang distribution authenticates with the cookie, so a
sandbox that cannot learn the cookie cannot run code on the hub. Every path to
the cookie is closed, and the ports are blocked as a second layer:

- **Files.** `Polianka.Sandbox.secret_masks/3` runs in every profile. It puts
  an empty tmpfs over `$POLIANKA_DATA` (cookie, secret_key_base, edge_token,
  core.db, edge.db, every session's run dir and the shared jcode home under
  `edge/`), `~/.jcode`, `~/.claude`, `~/.codex` and `~/.local/share/opencode`.
  It binds `/dev/null` over `$RELEASE_ROOT/releases/COOKIE`, `~/.erlang.cookie`
  and `$XDG_RUNTIME_DIR/jcode*.sock`. Then it replays the session's own binds
  under a masked dir (its jcode home, run dir and private tmp) and binds back
  `~/.jcode/builds` (the jcode binary) read-only. The daemon logs in with
  the auth in its own `JCODE_HOME`. jcode reads `~/.claude` style external
  credentials from under `JCODE_HOME/external`, never from the real home, so
  masking the user's copies does not break login. The session's own jcode
  home stays readable by its tools, because the daemon in the same sandbox
  needs it.
- **Environment.** bwrap `--unsetenv RELEASE_COOKIE SECRET_KEY_BASE
  POLIANKA_EDGE_TOKEN`, so a daemon launched from the node does not inherit them.
- **/proc.** Every profile has `--unshare-pid` and mounts its own `/proc`, so
  `/proc/<hub pid>/environ` (which holds `RELEASE_COOKIE`) is not visible.
- **Ports.** rel/vm.args.eex pins the distribution listener to 4370-4379, and
  `polianka-exec` gets `--deny-tcp-connect` for 4369 and that range
  (`Polianka.Sandbox.deny_tcp/1`, `config :polianka, :sandbox_deny_tcp`).
  This is a one-time ~33 ms cost at daemon exec. Children inherit it. Kernels
  below ABI 4 ignore it, and the masks above still hold. `rpc`/`remote` clients
  use remote.vm.args, so they are not pinned and still connect from outside.
- **Cookie mode.** rel/env.sh.eex runs `chmod 600` on the cookie at every
  boot. This does not stop the sandbox, because bwrap keeps the uid, but it
  stops other local users.

Tests: test/sandbox/secrets_test.exs asserts the plan (the last mount over
each sensitive path is a mask, own binds come back). e2e/sandbox/secrets_test.exs
runs bwrap + polianka-exec. Inside, reads, `$RELEASE_COOKIE`, epmd and a
dist-range port all fail, while another loopback port and the own run dir
still work.

## Sandbox `none` (still-open #5)

`Polianka.Sandbox.Session.input/1` raises `Polianka.Sandbox.Error` when the
access asks for `sandbox: none|off|false` and the session's `:role` is not
`manager`/`root`. A missing role counts as a child. `config :polianka,
:allow_sandbox_none, true` lifts this.
