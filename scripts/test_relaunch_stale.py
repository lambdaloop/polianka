"""Tests for scripts/relaunch-stale.sh: the wrapper around the rpc expression, run against a stub release.

The stub stands in for bin/polianka: it logs its argv (NUL separated) and prints STUB_OUT with exit STUB_RC.
HOME points into the temp dir so the real host cookie and unit environment are never read.
Run: python3 -m unittest scripts/test_relaunch_stale.py
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent


class RelaunchStaleTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.root = self.tmp / "root"
        (self.root / "scripts" / "rehearsal").mkdir(parents=True)
        shutil.copy(REPO / "scripts" / "relaunch-stale.sh", self.root / "scripts" / "relaunch-stale.sh")
        shutil.copy(REPO / "scripts" / "rehearsal" / "rpc.sh", self.root / "scripts" / "rehearsal" / "rpc.sh")
        data = self.root / "var" / "data"
        data.mkdir(parents=True)
        (data / "cookie").write_text("c" * 20)
        os.chmod(data / "cookie", 0o600)
        stub_dir = self.root / "var" / "releases" / "current" / "bin"
        stub_dir.mkdir(parents=True)
        stub = stub_dir / "polianka"
        stub.write_text('#!/bin/bash\nprintf "%s\\0" "$@" >> "$STUB_LOG"\nprintf "%s" "$STUB_OUT"\nexit "${STUB_RC:-0}"\n')
        os.chmod(stub, 0o755)
        self.log = self.tmp / "rpc.log"
        self.home = self.tmp / "home"
        self.home.mkdir()

    def run_script(self, *args, out="", rc=0):
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.home),
            "POLIANKA_ROOT": str(self.root),
            "STUB_LOG": str(self.log),
            "STUB_OUT": out,
            "STUB_RC": str(rc),
        }
        return subprocess.run(
            ["bash", str(self.root / "scripts" / "relaunch-stale.sh"), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def rpc_calls(self):
        if not self.log.exists():
            return []
        return [c for c in self.log.read_text().split("\0") if c]

    def expression(self):
        calls = self.rpc_calls()
        self.assertEqual(calls[:1], ["rpc"], calls)
        return calls[1]

    def test_unknown_dry_run_value_is_refused_without_rpc(self):
        r = self.run_script("maybe")
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("usage: relaunch-stale.sh", r.stderr)
        self.assertEqual(self.rpc_calls(), [])

    def test_no_argument_is_a_dry_run(self):
        r = self.run_script(out="RESULT ok 1 topic(s)\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('dry = "true" == "true"', self.expression())

    def test_false_is_the_real_run(self):
        r = self.run_script("false", out="RESULT ok 1 topic(s)\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('dry = "false" == "true"', self.expression())

    def test_expression_reads_every_topic_and_awaits_its_answer(self):
        self.run_script(out="RESULT ok 1 topic(s)\n")
        expr = self.expression()
        for needle in [
            "Polianka.TopicNode.Registry.read",
            "Polianka.Topic.command(tid, command.(), timeout)",
            "Polianka.Topic.await_command(tid, id, timeout)",
            '"op" => "relaunch_stale"',
            "RESULT ok",
        ]:
            self.assertIn(needle, expr)
        self.assertEqual(len(self.rpc_calls()), 2, "one rpc per run; the expression handles retries")

    def test_each_topic_result_is_printed_and_all_ok_exits_zero(self):
        out = "t1: current b2 as of 5 dry_run true\n  s1 stale queued\nRESULT ok 1 topic(s)\n"
        r = self.run_script(out=out)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("  s1 stale queued", r.stdout)
        self.assertIn("RESULT ok 1 topic(s)", r.stdout)

    def test_a_failed_topic_exits_one_and_is_printed(self):
        out = "t1: FAILED {:error, :timeout}\nRESULT FAILED 1 of 2 topic(s)\n"
        r = self.run_script(out=out)
        self.assertEqual(r.returncode, 1)
        self.assertIn("t1: FAILED {:error, :timeout}", r.stdout)

    def test_an_rpc_error_is_printed_not_swallowed(self):
        msg = "Cannot run --rpc-eval if the node is not alive\n"
        r = self.run_script(out=msg, rc=1)
        self.assertEqual(r.returncode, 1)
        self.assertIn("Cannot run --rpc-eval if the node is not alive", r.stdout)

    def test_no_result_line_exits_one(self):
        r = self.run_script(out="")
        self.assertEqual(r.returncode, 1)


if __name__ == "__main__":
    unittest.main()
