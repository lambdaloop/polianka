#!/usr/bin/env python3
"""bin/pjcode's arrow-key + fuzzy picker, driven through a pty with simulated key presses:
run with `python3 test/cli/pjcode_keys_test.py`. A fake `polianka` lists topics and echoes `OPEN <slug>`."""
import os, pty, select, shutil, subprocess, sys, tempfile, time

HERE = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
tmp = tempfile.mkdtemp(prefix="pjcode-keys-")
fake = os.path.join(tmp, "polianka")
LIST = "motobs\telixir\tidle\t2026-11-23T10:00\nold-one\tts\tidle\t2026-11-20T10:00\nzebra-study\telixir\tworking\t2026-11-19T10:00"
with open(fake, "w") as f:
    f.write('#!/usr/bin/env bash\nif [[ "$1 $2" == "topic list" ]]; then printf \'%s\\n\' "$FAKE_LIST"; else echo "OPEN $3"; fi\n')
os.chmod(fake, 0o755)

UP, DOWN, ENTER, BS, ESC = "\x1b[A", "\x1b[B", "\r", "\x7f", "\x1b"


def drive(keys, listing=LIST):
    env = dict(os.environ, PJCODE_POLIANKA=fake, FAKE_LIST=listing, TERM="xterm")
    env.pop("PJCODE_TTY_IN", None); env.pop("PJCODE_TTY_OUT", None)
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(tmp)
        os.execve(os.path.join(HERE, "bin", "pjcode"), ["pjcode"], env)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            if select.select([fd], [], [], 0.05)[0]:
                try:
                    d = os.read(fd, 65536)
                except OSError:
                    return
                if not d:
                    return
                buf += d

    drain(0.6)
    for k in keys:
        os.write(fd, k.encode())
        drain(0.15)
    drain(0.5)
    try:
        _, st = os.waitpid(pid, 0)
    except ChildProcessError:
        st = 0
    return buf.decode(errors="replace"), os.waitstatus_to_exitcode(st)


fail = 0


def check(name, keys, want, code=0, listing=LIST):
    global fail
    out, rc = drive(keys, listing)
    got = [l.strip() for l in out.replace("\r", "\n").split("\n") if l.strip().startswith("OPEN ")]
    ok = (got == [want] if want else not got) and rc == code
    print(("ok - " if ok else "FAIL - ") + name + ("" if ok else f": got {got} rc={rc} want {want!r} rc={code}\n{out!r}"))
    fail |= not ok


check("Enter opens the newest", [ENTER], "OPEN motobs")
check("down, Enter opens the second", [DOWN, ENTER], "OPEN old-one")
check("down down, Enter opens the third; a third down stays", [DOWN, DOWN, DOWN, ENTER], "OPEN zebra-study")
check("application-mode arrows (ESC O B) work", ["\x1bOB", ENTER], "OPEN old-one")
check("up at the top stays on the first", [UP, UP, ENTER], "OPEN motobs")
check("down then up returns to the first", [DOWN, UP, ENTER], "OPEN motobs")
check("typing filters: 'old' opens old-one", list("old") + [ENTER], "OPEN old-one")
check("fuzzy subsequence: 'mtb' opens motobs", list("mtb") + [ENTER], "OPEN motobs")
check("best match first: 'o' puts the prefix match old-one on top", ["o", ENTER], "OPEN old-one")
check("fuzzy then arrow: 'o' matches old-one and motobs, down picks the second", ["o", DOWN, ENTER], "OPEN motobs")
check("backspace widens the filter again", list("zq") + [BS, ENTER], "OPEN zebra-study")
check("no match: Enter creates a new topic from the typed text", list("My New Topic!") + [ENTER], "OPEN my-new-topic")
check("number picks that row of the full list", ["3", ENTER], "OPEN zebra-study")
check("a number out of range is an error", ["9", ENTER], None, code=2)
check("Esc cancels without opening", [ESC], None, code=1)
check("no topics yet: Enter uses the folder name", [ENTER], "OPEN " + os.path.basename(tmp).replace("_", "-").lower(), listing="")
shutil.rmtree(tmp, ignore_errors=True)
sys.exit(fail)
