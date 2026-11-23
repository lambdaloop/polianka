#!/usr/bin/env bash
# bin/polianka must exec the reply's command (the jcode TUI) with the terminal's own stdin/stdout, not a pipe:
# run with `bash test/cli/polianka_tty_test.sh`. A fake release answers `rpc` with an `exec` of a tty probe.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/polianka-tty-XXXXXX")"; trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/release" <<'EOF'
#!/usr/bin/env bash
printf 'exec\nbash\n-c\n[ -t 0 ] && [ -t 1 ] && echo TTY-OK || echo "NOT-A-TTY stdin=$([ -t 0 ] && echo tty || echo no) stdout=$([ -t 1 ] && echo tty || echo no)"\n'
EOF
chmod +x "$tmp/release"
export POLIANKA_RELEASE="$tmp/release" RELEASE_COOKIE=test
fail=0
check() { if [[ "$2" == *"$3"* ]]; then echo "ok - $1"; else echo "FAIL - $1: got [$2] want [$3]"; fail=1; fi; }
if command -v script >/dev/null; then
  out="$(script -qec "$here/bin/polianka topic open x" /dev/null </dev/null | tr -d '\r')"
else
  out="$(python3 - "$here/bin/polianka" <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], [sys.argv[1], "topic", "open", "x"])
buf = b""
while True:
    try: d = os.read(fd, 4096)
    except OSError: break
    if not d: break
    buf += d
print(buf.decode().replace("\r", ""))
PY
)"
fi
check "exec'd command keeps the terminal's stdin and stdout" "$out" "TTY-OK"
# a failing rpc still shows its message and exits 1
cat >"$tmp/release" <<'EOF'
#!/usr/bin/env bash
echo "boom: edge down"; exit 1
EOF
out="$("$here/bin/polianka" topic list 2>&1 || true)"
check "a failed rpc prints its error" "$out" "boom: edge down"
exit $fail
