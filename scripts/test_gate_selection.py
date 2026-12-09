#!/usr/bin/env python3
"""Regression test for scripts/gate.sh: a branch that selects no test file must run the full suite, never pass
without tests. Runs the real gate.sh in a temp git repo with a stub `mix` (no Elixir toolchain, no network).

Run: python3 scripts/test_gate_selection.py
"""

import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent

STUB_MIX = """#!/bin/sh
echo "$@" >> "$STUB_LOG"
case "$1" in
  lint) exit 0 ;;
  test) exit "${STUB_TEST_RC:-0}" ;;
esac
exit 0
"""


def git(cwd, *args):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)


class GateSelectionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="gate-selection-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        repo = self.tmp / "repo"
        (repo / "scripts").mkdir(parents=True)
        shutil.copy2(HERE / "gate.sh", repo / "scripts" / "gate.sh")
        shutil.copy2(HERE / "affected_tests.py", repo / "scripts" / "affected_tests.py")
        mix = repo / ".pixi" / "envs" / "default" / "bin" / "mix"
        mix.parent.mkdir(parents=True)
        mix.write_text(STUB_MIX)
        mix.chmod(mix.stat().st_mode | stat.S_IEXEC)
        for d in ("var/mix", "var/hex", "deps"):
            (repo / d).mkdir(parents=True)
        (repo / "README.md").write_text("base\n")
        git(repo, "init", "-q")
        git(repo, "symbolic-ref", "HEAD", "refs/heads/main")
        git(repo, "add", "-A")
        git(repo, "-c", "user.name=gate-test", "-c", "user.email=gate-test@example.invalid", "commit", "-qm", "base")
        self.repo = repo
        self.log = self.tmp / "mix.log"
        self.tmpdir = self.tmp / "tmpdir"
        self.tmpdir.mkdir()

    def run_gate(self, *args, test_rc=0):
        if self.log.exists():
            self.log.unlink()
        env = dict(os.environ, TMPDIR=str(self.tmpdir), STUB_LOG=str(self.log), STUB_TEST_RC=str(test_rc))
        proc = subprocess.run(
            ["bash", "scripts/gate.sh", *args], cwd=self.repo, env=env, capture_output=True, text=True, timeout=300
        )
        calls = self.log.read_text().splitlines() if self.log.exists() else []
        return proc, calls

    def test_empty_selection_runs_the_full_suite(self):
        proc, calls = self.run_gate()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(calls, ["lint", "test"])
        self.assertIn("running the full suite", proc.stdout)

    def test_empty_selection_fails_when_the_suite_fails(self):
        proc, calls = self.run_gate(test_rc=1)
        self.assertNotEqual(proc.returncode, 0, "an empty selection must never pass without running tests")
        self.assertIn("gate: FAIL", proc.stdout)
        self.assertEqual(calls, ["lint", "test"])

    def test_named_files_run_only_those(self):
        proc, calls = self.run_gate("test/topic/a_test.exs")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(calls, ["lint", "test test/topic/a_test.exs"])


if __name__ == "__main__":
    unittest.main()
