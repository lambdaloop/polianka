#!/usr/bin/env python3
"""Pick the test files a land's diff can affect. The full suite runs on a schedule (scripts/full_suite.sh).

Usage: scripts/affected_tests.py [base-ref]      run from the worktree (default base: main)
       scripts/affected_tests.py --files a,b     treat exactly these paths as the diff (testing)

Prints the test files to run, one per line, and a one-line reason on stderr.
Exit 0: run the printed files (none printed: nothing to test).
jcode/ (the Rust workspace) is not Elixir: scripts/land_check.sh checks it with cargo instead.
Exit 3: run the full suite. The reason says why: a non-Elixir or unknown file changed (config, mix files,
scripts, lint rules, templates, test helpers), a source file was deleted or defines no module, an
affected config or mix file names a changed module, or the subset is over half the suite.
Exit 1: the diff could not be read.

Dependencies come from the names in each file. A file depends on a module when it names the module or a
submodule of it, or names the module's parent namespace and the module's last segment appears in the file
(`alias A.B` then `C.Last`, or `alias A.B.{C, Last}`). Dependencies are followed transitively through lib/
and test/support/. A test that spells a path under lib/ (a source-scanning test) is always selected.
Dynamic dispatch, config-driven modules and runtime data are not traced: the scheduled full suite is the backstop.
"""
import os
import re
import subprocess
import sys

SUBSET, FULL, FAILED = 0, 3, 1
NAME = r"[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*"
CHAIN = re.compile(r"\b" + NAME)
TOKEN = re.compile(r"\b[A-Z][A-Za-z0-9_]*")
DEF = re.compile(r"^\s*(?:defmodule|defprotocol)\s+(" + NAME + ")", re.M)
LIBPATH = re.compile(r"[\"']lib/")
MAX_SUBSET_SHARE = 0.5
MAX_CHANGED_SRC = 40


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def classify(path):
    """'src' (lib or test/support Elixir), 'test', 'ignore', or a reason string for a full run."""
    if path.endswith(".md") and not path.startswith(("lib/", "test/")):
        return "ignore"
    if path.startswith("jcode/"):
        return "ignore"  # the Rust workspace: scripts/land_check.sh checks it with cargo
    if path.startswith(("lib/", "test/support/")):
        return "src" if path.endswith(".ex") else f"non-Elixir file {path} in source"
    if path.startswith("test/"):
        if path.endswith("_test.exs"):
            return "test"
        return f"test helper {path}"
    return f"{path} is not traced"


def main(argv):
    base = "main"
    explicit = None
    if len(argv) >= 2 and argv[0] == "--files":
        explicit = [p for p in argv[1].split(",") if p]
    elif argv:
        base = argv[0]
    try:
        tracked = git("ls-files").split("\n")
        if explicit is None:
            changed = [p for p in git("diff", "--name-only", "--no-renames", f"{base}...HEAD").split("\n") if p]
        else:
            changed = explicit
    except subprocess.CalledProcessError as err:
        print(f"affected tests: cannot read the diff ({err.stderr or err})", file=sys.stderr)
        return FAILED

    changed_src, changed_tests = set(), set()
    for path in changed:
        exists = os.path.exists(path)
        kind = classify(path)
        if kind == "ignore":
            continue
        if kind == "test":
            if exists:
                changed_tests.add(path)
            continue
        if kind == "src":
            if not exists:
                return reason_full(f"deleted source file {path}")
            changed_src.add(path)
            continue
        return reason_full(kind)
    if len(changed_src) > MAX_CHANGED_SRC:
        return reason_full(f"{len(changed_src)} source files changed (over {MAX_CHANGED_SRC})")

    src_files, test_files, cons_files = set(), set(), set()
    for path in tracked:
        if path.startswith(("lib/", "test/support/")) and path.endswith(".ex"):
            src_files.add(path)
        elif path.startswith("test/") and path.endswith("_test.exs"):
            test_files.add(path)
        elif path.startswith(("config/", "rel/")) or path == "mix.exs":
            cons_files.add(path)

    defs, chains, tokens, texts = {}, {}, {}, {}
    index_pref, index_exact = {}, {}
    for path in src_files | test_files | cons_files:
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        texts[path] = text
        defs[path] = DEF.findall(text)
        found = set(CHAIN.findall(text))
        chains[path] = found
        tokens[path] = set(TOKEN.findall(text))
        for chain in found:
            index_exact.setdefault(chain, set()).add(path)
            parts = chain.split(".")
            for i in range(1, len(parts) + 1):
                index_pref.setdefault(".".join(parts[:i]), set()).add(path)

    for path in changed_src:
        if path not in defs:
            return reason_full(f"{path} could not be read")
        if not defs[path]:
            return reason_full(f"{path} defines no module (nothing to trace)")

    hit = set()
    affected_src = set(changed_src)
    queue = list(changed_src)
    done_mods = set()
    while queue:
        src = queue.pop()
        for mod in defs.get(src, []):
            if mod in done_mods:
                continue
            done_mods.add(mod)
            deps = set(index_pref.get(mod, ()))
            parent, _, last = mod.rpartition(".")
            if parent:
                for path in index_exact.get(parent, ()):
                    if last in tokens.get(path, ()):
                        deps.add(path)
            hit |= deps
            for path in deps:
                if path in src_files and path not in affected_src:
                    affected_src.add(path)
                    queue.append(path)

    for path in hit & cons_files:
        return reason_full(f"{path} names a changed module (config or mix file)")

    selected = set(changed_tests) | (hit & test_files)
    if changed_src:
        selected |= {path for path in test_files if LIBPATH.search(texts.get(path, ""))}
    selected = sorted(path for path in selected if path in test_files)

    if test_files and len(selected) > MAX_SUBSET_SHARE * len(test_files):
        return reason_full(f"the subset is {len(selected)} of {len(test_files)} test files (over half)")

    print(
        f"affected tests: {len(changed_src)} changed source, {len(affected_src)} affected source, "
        f"{len(selected)} of {len(test_files)} test files",
        file=sys.stderr,
    )
    for path in selected:
        print(path)
    return SUBSET


def reason_full(reason):
    print(f"full suite: {reason}", file=sys.stderr)
    return FULL


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
