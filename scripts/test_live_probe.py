#!/usr/bin/env python3
"""Tests for scripts/live-probe.sh: ids are checked before any rpc, one read-only expression runs, and a
probe that prints no result line or whose rpc fails exits 1. The rpc is a stub; when elixir is on PATH the
generated expression is also parsed, so a syntax slip in the heredoc fails here."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "live-probe.sh"
TOPIC = "t_01M7RSD40DESBM5PFYE2XH9JFC"
SESSION = "s_01M7RSK71ZP0EJNDVY621WQXJ4"
STUB_RPC = '#!/usr/bin/env bash\nprintf "%s\\0" "$@" > "$STUB_LOG"\nprintf "%s\\n" "$STUB_OUT"\nexit "${STUB_RC:-0}"\n'


class LiveProbeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="live-probe-"))
        (self.tmp / "scripts" / "rehearsal").mkdir(parents=True)
        shutil.copy(SCRIPT, self.tmp / "scripts" / "live-probe.sh")
        rpc = self.tmp / "scripts" / "rehearsal" / "rpc.sh"
        rpc.write_text(STUB_RPC)
        rpc.chmod(0o755)
        self.log = self.tmp / "rpc.log"

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_probe(self, topic, session, out="probe done\nRESULT probe done", rc="0"):
        env = dict(os.environ, STUB_LOG=str(self.log), STUB_OUT=out, STUB_RC=rc)
        p = subprocess.run(
            ["bash", str(self.tmp / "scripts" / "live-probe.sh"), topic, session],
            capture_output=True, text=True, env=env, timeout=30,
        )
        return p

    def rpc_calls(self):
        if not self.log.exists():
            return []
        return [a for a in self.log.read_bytes().split(b"\0") if a]

    def test_bad_topic_is_refused_before_any_rpc(self):
        p = self.run_probe("t_x;rm -rf /", SESSION)
        self.assertEqual(p.returncode, 2, p.stderr)
        self.assertEqual(self.rpc_calls(), [])

    def test_bad_session_is_refused_before_any_rpc(self):
        for bad in ["", "s_", "x_123", "s_ab cd", "s_a\"b", "s_a$(id)"]:
            with self.subTest(session=bad):
                p = self.run_probe(TOPIC, bad)
                self.assertEqual(p.returncode, 2, p.stderr)
                self.assertEqual(self.rpc_calls(), [])

    def test_valid_ids_run_one_read_only_expression_and_relay_it(self):
        p = self.run_probe(TOPIC, SESSION)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("RESULT probe done", p.stdout)
        calls = self.rpc_calls()
        self.assertEqual(len(calls), 1)
        expr = calls[0].decode()
        self.assertIn(f'tid = "{TOPIC}"', expr)
        self.assertIn(f'sid = "{SESSION}"', expr)
        self.assertIn('Polianka.Topic.Tables.row(tid, "sessions", sid)', expr)
        self.assertIn("PoliankaWeb.Read.node(sid)", expr)
        # the page's own read path: Data.read, the machine router and its home read
        self.assertIn("PoliankaWeb.Components.Data.read(:node, [sid])", expr)
        self.assertIn("PoliankaWeb.Read.Select.machine(sid)", expr)
        self.assertIn("Polianka.Machine.Pages.call(t, {:home, :node, sid, []})", expr)
        self.assertNotIn("$", expr)
        for write in ["Tables.put", "Tables.write", "Topic.command", "Repo", "delete"]:
            self.assertNotIn(write, expr)

    def test_output_without_result_line_fails(self):
        p = self.run_probe(TOPIC, SESSION, out="whereis #Ref<0.1>")
        self.assertEqual(p.returncode, 1)

    def test_rpc_error_is_printed_and_fails(self):
        p = self.run_probe(TOPIC, SESSION, out="** (exit) no connection", rc="1")
        self.assertEqual(p.returncode, 1)
        self.assertIn("no connection", p.stdout)

    def test_expression_parses(self):
        elixir = shutil.which("elixir")
        if elixir is None:
            self.skipTest("elixir not on PATH")
        self.run_probe(TOPIC, SESSION)
        expr = self.rpc_calls()[0].decode()
        # a clean environment: an inherited release variable makes erl boot from that release instead
        env = {
            "PATH": os.path.dirname(elixir) + ":/usr/bin:/bin",
            "HOME": os.environ.get("HOME", ""),
            "LANG": "C.UTF-8",
            "ELIXIR_ERL_OPTIONS": "+fnu",
            "EXPR": expr,
        }
        p = subprocess.run(
            [elixir, "-e", 'Code.string_to_quoted!(System.get_env("EXPR")); IO.puts("PARSE_OK")'],
            capture_output=True, text=True, env=env, timeout=60, cwd=self.tmp,
        )
        self.assertIn("PARSE_OK", p.stdout, p.stdout + p.stderr)


if __name__ == "__main__":
    unittest.main()
