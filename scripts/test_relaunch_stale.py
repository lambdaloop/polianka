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

    def test_offline_topics_are_skipped_and_exit_zero(self):
        out = "t1: current b2 as of 5 dry_run true\nt2: skipped: node offline\nRESULT ok 1 topic(s), 1 skipped: node offline\n"
        r = self.run_script(out=out)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("t2: skipped: node offline", r.stdout)

    def test_a_live_failure_beside_offline_topics_still_exits_one(self):
        out = "t1: skipped: node offline\nt2: FAILED {:error, :timeout}\nRESULT FAILED 1 of 2 topic(s)\n"
        r = self.run_script(out=out)
        self.assertEqual(r.returncode, 1)

    @unittest.skipUnless(shutil.which("elixir"), "needs the elixir CLI")
    def test_expression_runs_and_classifies_offline_topics(self):
        # Run the real expression under Elixir with stub topic modules, then feed its output to the wrapper.
        self.run_script(out="")
        expr_file = self.tmp / "expr.exs"
        expr_file.write_text(PRELUDE + "\n" + self.expression())
        r = subprocess.run(["elixir", str(expr_file)], capture_output=True, text=True, timeout=120)
        self.assertIn("live1: current f1 as of 1 dry_run true", r.stdout, r.stderr)
        self.assertIn("dead1: skipped: node offline", r.stdout)
        self.assertIn("down1: skipped: node offline", r.stdout)
        self.assertIn("bad1: FAILED :timeout", r.stdout)
        self.assertIn("RESULT FAILED 1 of 4 topic(s)", r.stdout)
        wrapped = self.run_script(out=r.stdout)
        self.assertEqual(wrapped.returncode, 1, wrapped.stdout)


PRELUDE = '''
defmodule Polianka.Config do
  def get(:topic_call_ms), do: 1000
  def get(:data_dir), do: "/unused"
end

defmodule Polianka.TopicNode.Registry do
  def read(_dir), do: %{"live1" => %{}, "dead1" => %{}, "down1" => %{}, "bad1" => %{}}
end

defmodule Polianka.Topic do
  def command(tid, _cmd, _timeout), do: {:ok, %{"id" => "cmd-" <> tid}}

  def await_command("live1", _id, _t),
    do: {:ok, %{"status" => "ok", "data" => %{"probed" => true, "current" => "f1", "as_of" => 1, "dry_run" => true, "sessions" => []}}}

  def await_command("dead1", _id, _t), do: {:error, :offline_node}
  def await_command("down1", _id, _t), do: {:error, {:store_unavailable, {:error, {:topic_node_down, "x"}}}}
  def await_command("bad1", _id, _t), do: {:error, :timeout}
end
'''


if __name__ == "__main__":
    unittest.main()
