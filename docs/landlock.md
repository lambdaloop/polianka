# polianka-exec: kernel-enforced file and network access (Landlock)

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
