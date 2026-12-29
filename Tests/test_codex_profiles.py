"""Only synthetic Codex homes and processes."""
import os
from pathlib import Path
import sys
import subprocess
from tempfile import TemporaryDirectory
from threading import Barrier
from concurrent.futures import ThreadPoolExecutor
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import provider_cli as cli
import agent_routing
import engine


class ProfileTests(unittest.TestCase):
    def test_overlapping_homes(self):
        with TemporaryDirectory() as d, patch.dict(os.environ, CODEX_HOME="original"):
            root = Path(d)
            names = ["a"*32, "b"*32]
            gate = Barrier(3)
            def read(account):
                with cli.codex_profile(root, account):
                    gate.wait(timeout=10)
                    home = subprocess.check_output([sys.executable, "-c", "import os; print(os.environ['CODEX_HOME'])"],
                                                   env=cli._environment(root), text=True).strip()
                self.assertEqual(cli._environment(root)["CODEX_HOME"], "original")
                return home
            paths = [root / "CodexAccounts" / name for name in names]
            for path in paths:
                path.mkdir(parents=True)
            with ThreadPoolExecutor(3) as pool:
                self.assertEqual(list(pool.map(read, names + [None])), [str(p) for p in paths] + ["original"])

    def test_invalid_or_missing(self):
        for account in ("unknown", 123, "../outside", "", "F"*32):
            with self.assertRaises(ValueError):
                agent_routing.codex_speed("codex", {"codexAccount": account})
        with TemporaryDirectory() as d, self.assertRaises(cli.PublicError):
            with cli.codex_profile(Path(d), "c"*32):
                self.fail("missing account should not use the system profile")

    def test_profile_probe_and_routing(self):
        name = "d"*32
        settings = {"codexFast": False, "codexAccount": name}
        self.assertEqual(agent_routing.codex_speed("codex", settings), settings)
        self.assertEqual(agent_routing.codex_speed("codex", {"codexAccount":"default"}), {})
        self.assertEqual(agent_routing.codex_speed("claude", settings), {})
        with TemporaryDirectory() as d:
            root = Path(d)
            path = root / "CodexAccounts" / name
            path.mkdir(parents=True)
            events = []
            class Host:
                transport = None
                publish = events.append
            host = Host()
            host.root = root
            def sample(*args):
                self.assertEqual(cli._environment(root)["CODEX_HOME"], str(path))
                return {"available": True}
            with patch.object(cli, "probe", sample), patch.object(engine.quota, "read", sample):
                engine.Engine.probe_codex_account(host, name)
            self.assertEqual(events[0]["ticket"], name)
            self.assertIn("quota", events[0])

    def test_resume_and_steering_use_account_identity(self):
        from threading import RLock
        host = engine.Engine.__new__(engine.Engine)
        host.stateLock = RLock()
        host.restored = False
        host.visible = lambda row: True
        a = dict(sid="1"*32, jid="2"*32, provider="codex", project="/synthetic", started=1,
                 phase="done", _initialized=True, native="thread-a", codexAccount="a"*32)
        b = dict(a, jid="3"*32, started=2, native="thread-b", codexAccount="b"*32)
        host.turns = {t["jid"]: t for t in (a, b)}
        next_turn = dict(a, started=3, jid="4"*32)
        self.assertEqual(host.continuation(next_turn, True), (True, "thread-a", [b["jid"]]))
        self.assertEqual(host.continuation(dict(next_turn, codexAccount=None), True),
                         (False, "", [a["jid"], b["jid"]]))
        host.queues = {b["sid"]: [b]}
        host.can_steer = host.can_promote = lambda _: True
        with self.assertRaisesRegex(ValueError, "引导"):
            host.add_steer(next_turn, b["jid"])
