"""Exercise SSH startup and teardown without a network connection or real accounts."""

import json
import sys
import tempfile
import threading
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_tunnel
import transport

FAKE_SSH = r"""
import json, sys, time
from pathlib import Path
home = Path(__file__).parent
with open(home / "calls", "a") as f:
    print(json.dumps(sys.argv[1:]), file=f)
mode = (home / "mode").read_text()
if mode == "offline":
    print("ready", file=sys.stderr)
    print("connection reset MOCK_PRIVATE_TEXT", file=sys.stderr)
    sys.exit(255)
if mode in ("denied", "stale"):
    if mode == "stale":
        (home / "mode").write_text("ready")
    print("remote port forwarding failed MOCK_PRIVATE_TEXT", file=sys.stderr)
    sys.exit(255)
print("banner\nrea", end="", flush=True)
if mode == "partial":
    time.sleep(10)
time.sleep(0.01)
print("dy", flush=True)
if mode == "stuck":
    time.sleep(10)
sys.stdin.buffer.read()
"""


class TunnelTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="liny test ")
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name)
        ssh = self.path / "ssh"
        ssh.write_text("#!" + sys.executable + "\n" + FAKE_SSH)
        ssh.chmod(0o700)
        self.mode = self.path / "mode"
        self.mode.write_text("ready")
        self.states = []
        self.transport = SimpleNamespace(
            _id=transport._id,
            _HOST="fixture@local",
            _SSH=[
                str(ssh),
                "-T",
                "-o",
                "StrictHostKeyChecking=yes",
                "-o",
                "ClearAllForwardings=yes",
                "-oControlMaster=auto",
                "-o",
                "ControlPath=existing",
                "-o",
                "ControlPersist=90",
                "-i",
                "/fake/identity",
            ],
            _state=self.state,
            Offline=transport.Offline,
        )
        self.jid = uuid.uuid4().hex
        self.local = str(self.path / "client.sock")
        self.tunnel = mcp_tunnel.Tunnel(self.transport, self.jid, self.local)
        self.addCleanup(self.tunnel.close)

    def state(self, op, jid):
        self.states.append((op, jid))
        return {"mcp_prepare": "ready", "mcp_cleanup": "removed"}[op]

    def calls(self):
        return [
            json.loads(line) for line in (self.path / "calls").read_text().splitlines()
        ]

    def test_dedicated_forward_idempotent_setup_and_close(self):
        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(lambda _: self.tunnel.ensure(), range(4)))
        [argv] = self.calls()
        remote = f"/tmp/liny-{self.jid}/mcp.sock"
        self.assertEqual(argv[argv.index("-R") + 1], f"{remote}:{self.local}")
        self.assertEqual(argv[-2], self.transport._HOST)
        self.assertIn(f"test -S {remote} && echo ready", argv[-1])
        self.assertNotIn(self.local, argv[-1])
        self.assertIn("StrictHostKeyChecking=yes", argv)
        self.assertIn("/fake/identity", argv)
        self.assertIn("ExitOnForwardFailure=yes", argv)
        self.assertIn("ControlMaster=no", argv)
        self.assertIn("ControlPath=none", argv)
        self.assertIn("ControlPersist=no", argv)
        self.assertNotIn("ClearAllForwardings", " ".join(argv))
        self.assertNotIn("ControlMaster=auto", " ".join(argv))
        self.assertNotIn("ControlPath=existing", argv)
        self.assertIn("ClearAllForwardings=yes", self.transport._SSH)
        self.assertEqual(self.states, [("mcp_prepare", self.jid)])
        proc = self.tunnel._proc
        self.tunnel.close()
        self.tunnel.close()
        self.assertEqual(proc.poll(), 0)
        self.assertEqual(
            self.states, [("mcp_prepare", self.jid), ("mcp_cleanup", self.jid)]
        )

    def test_reconnect_after_client_dies(self):
        self.tunnel.ensure()
        proc = self.tunnel._proc
        proc.kill()
        proc.wait(timeout=1)
        self.tunnel.ensure()
        first, second = self.calls()
        self.assertEqual(first, second)
        self.assertIsNone(self.tunnel._proc.poll())
        self.assertEqual(
            [op for op, _ in self.states], ["mcp_prepare", "mcp_cleanup", "mcp_prepare"]
        )

    def test_offline_retries_and_no_stderr_as_handshake(self):
        self.mode.write_text("offline")
        with self.assertRaises(transport.Offline) as ex:
            self.tunnel.ensure()
        self.assertNotIn("MOCK_PRIVATE_TEXT", str(ex.exception))
        self.mode.write_text("ready")
        self.tunnel.ensure()
        self.assertEqual(len(self.calls()), 2)

    def test_rejected_forward_is_reported_without_diagnostics(self):
        self.mode.write_text("denied")
        with self.assertRaisesRegex(RuntimeError, "SSH 转发") as ex:
            self.tunnel.ensure()
        self.assertNotIn("MOCK_PRIVATE_TEXT", str(ex.exception))
        self.tunnel.close()
        self.assertEqual(self.states[-1], ("mcp_cleanup", self.jid))

    def test_stale_socket_from_previous_app_session(self):
        self.mode.write_text("stale")
        self.tunnel.ensure()
        first, second = self.calls()
        self.assertEqual(first, second)
        self.assertEqual(
            [op for op, _ in self.states], ["mcp_prepare", "mcp_cleanup", "mcp_prepare"]
        )

    def test_close_during_preparation_cannot_launch_a_late_client(self):
        started, release = threading.Event(), threading.Event()

        def prepare(op, jid):
            if op == "mcp_prepare":
                started.set()
                release.wait(3)
            return self.state(op, jid)

        self.transport._state = prepare
        with ThreadPoolExecutor(max_workers=2) as pool:
            ensure = pool.submit(self.tunnel.ensure)
            self.assertTrue(started.wait(1))
            close = pool.submit(self.tunnel.close)
            self.assertTrue(self.tunnel._closed.wait(1))
            release.set()
            close.result(timeout=2)
            with self.assertRaises(RuntimeError):
                ensure.result(timeout=2)
        self.assertFalse((self.path / "calls").exists())
        self.assertEqual(self.states[-1], ("mcp_cleanup", self.jid))

    def test_partial_output_cannot_stall_startup(self):
        self.mode.write_text("partial")
        with patch.object(mcp_tunnel, "_START_TIMEOUT", 0.3):
            start = time.monotonic()
            with self.assertRaises(transport.Offline):
                self.tunnel.ensure()
            self.assertLess(time.monotonic() - start, 2)
        self.assertIsNone(self.tunnel._proc)

    def test_close_reaps_stuck_process_and_bounds_offline_cleanup(self):
        self.mode.write_text("stuck")
        self.tunnel.ensure()
        proc = self.tunnel._proc
        release = threading.Event()
        self.addCleanup(release.set)

        def slow_cleanup(op, jid):
            self.state(op, jid)
            release.wait(5)
            raise transport.Offline()

        self.transport._state = slow_cleanup
        start = time.monotonic()
        self.tunnel.close()
        self.assertLess(time.monotonic() - start, 2)
        self.assertIsNotNone(proc.poll())
        self.assertEqual(self.states[-1], ("mcp_cleanup", self.jid))

    def test_invalid_id_and_paths_fail_before_preparation(self):
        for jid, local in [
            (self.jid + ";", self.local),
            (self.jid, "relative"),
            (self.jid, "/path:123"),
            (self.jid, "/path\n"),
        ]:
            with self.subTest(jid=jid, local=local), self.assertRaises(ValueError):
                mcp_tunnel.Tunnel(self.transport, jid, local)
        self.assertEqual(self.states, [])

    def test_only_explicit_agent_opt_in_is_sent(self):
        user = {"type": "user", "message": {"role": "user", "content": "test"}}
        for mode in ("ask", "edit", "agent"):
            for enabled in (True, False, 1, "true", None):
                options = {"mode": mode, "mcp": enabled, "local_path": self.local}
                conf, body = map(
                    json.loads, transport._payload(self.jid, user, options).splitlines()
                )
                self.assertEqual(body, user)
                self.assertNotIn("local_path", conf)
                if mode == "agent" and enabled is True:
                    self.assertIs(conf["mcp"], True)
                else:
                    self.assertNotIn("mcp", conf)


if __name__ == "__main__":
    unittest.main()
