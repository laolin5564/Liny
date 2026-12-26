"""Configured hosts use synthetic transports. Local work uses a temporary HOME.

Tests never bootstrap a launchd task, invoke an installed Claude or open SSH.
"""

from __future__ import annotations

import json
import os
import socket
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_tunnel
import transport


class TargetTests(unittest.TestCase):
    def test_missing_target_does_not_run_commands(self):
        with patch.object(
            transport.subprocess,
            "run",
            side_effect=AssertionError("unexpected command"),
        ):
            for target in (transport, transport.for_target(None)):
                result = target.doctor()
                self.assertFalse(result["online"] or result["auth"])
                self.assertEqual(result["authState"], "unknown")
                self.assertIn("选择", result["message"])
                with self.assertRaisesRegex(RuntimeError, "选择"):
                    target.poll(uuid.uuid4().hex, 0)
                with self.assertRaisesRegex(RuntimeError, "选择"):
                    target.discover_sessions()
                with self.assertRaisesRegex(RuntimeError, "选择"):
                    target._sync("src", "dest")

    def test_reject_invalid_destination_before_any_io(self):
        for value in (
            True,
            1,
            [],
            " ",
            "@host",
            "-T",
            "alias --help",
            "bad\nhost",
            "a:b",
            "user@other@host",
            "/tmp/host",
            "name;other",
            "x/$HOME",
        ):
            with self.subTest(value=value), self.assertRaises(ValueError):
                transport.for_target(value)

    def test_isolated_parallel_targets_and_ssh_aliases(self):
        first = transport.for_target("  test_user@worker-1.local  ")
        second = transport.for_target("work_alias")
        self.assertEqual(first.target, "test_user@worker-1.local")
        self.assertFalse(second.local)
        self.assertIsNot(first._SSH, second._SSH)
        self.assertNotIn("-i", first._SSH)
        self.assertNotIn("-F", mcp_tunnel._dedicated_ssh(first._SSH))
        calls = []

        def run(argv, payload, timeout):
            host = argv[-2]
            calls.append((host, "install" if payload else "command"))
            return (
                b""
                if payload
                else (b"ok 1.0\n" if host == first.target else b"no_login 1.1\n")
            )

        with patch.object(transport, "_run", side_effect=run), ThreadPoolExecutor(
            4
        ) as pool:
            results = list(
                pool.map(lambda instance: instance.doctor(), [first, second] * 8)
            )
        self.assertEqual(
            [v["authState"] for v in results], ["official", "signedOut"] * 8
        )
        for host in (first.target, second.target):
            self.assertEqual(calls.count((host, "install")), 1)
            self.assertEqual(calls.count((host, "command")), 8)
        self.assertEqual(first._root, f"{first.target}:{transport._REMOTE}")
        self.assertEqual(second._root, f"{second.target}:{transport._REMOTE}")

    def test_status_distinguishes_account_key_and_transient_faults(self):
        link = transport.for_target("")
        for code, state in (
            ("missing_cli", "missing"),
            ("no_login", "signedOut"),
            ("key_auth", "key"),
            ("auth_unavailable", "unknown"),
            ("health_timeout", "unknown"),
            ("wrong_provider", "unknown"),
            ("wrong_plan", "unknown"),
        ):
            raw = f'{code} 1.0\n{{"email":"SENSITIVE","plan":"Max"}}'.encode()
            with self.subTest(code=code), patch.object(link, "_call", return_value=raw):
                d = link.doctor()
                self.assertFalse(d["auth"])
                self.assertEqual(d["authState"], state)
                self.assertEqual(d["plan"], "")
                self.assertNotIn("SENSITIVE", str(d))


@unittest.skipUnless(sys.platform == "darwin", "macOS controller and rsync")
class LocalTransportTests(unittest.TestCase):
    def setUp(self):
        temp = self.enterContext(tempfile.TemporaryDirectory(prefix="ly-", dir="/tmp"))
        self.home = Path(temp)
        # Resolve the synthetic HOME at target creation, not at each call.
        with patch.dict(os.environ, HOME=temp):
            self.local = transport.for_target("")
        self.assertTrue(self.local.local)
        self.root = self.home / transport._REMOTE
        self.jid, self.sid = uuid.uuid4().hex, uuid.uuid4().hex
        self.stubbed = False
        run = transport.subprocess.run

        def isolated(argv, *args, **kwargs):
            self.assertNotIn(argv[0], ["/usr/bin/ssh", "/bin/launchctl"])
            if argv[0] == "/bin/sh":
                self.assertEqual(kwargs["env"]["HOME"], temp)
                self.assertNotIn("ANTHROPIC_API_KEY", kwargs["env"])
                self.assertNotIn("quota", argv[-1])
                if not self.stubbed:
                    self.assertNotIn("doctor", argv[-1])
                    self.assertNotIn(" start ", argv[-1])
            if argv[0] == "/usr/bin/rsync":
                self.assertNotIn("-e", argv)
                self.assertNotIn("--compress", argv)
            return run(argv, *args, **kwargs)

        self.enterContext(
            patch.object(transport.subprocess, "run", side_effect=isolated)
        )

    def test_local_doctor_dispatch_resume_and_receive_with_fake_desktop(self):
        from test_transport_remote import FAKE_CLI

        # Execute the real protocol against only the fixture CLI. Replace
        # launchctl in this temporary copy with a synchronous plist runner.
        cli = self.home / ".local/bin/claude"
        cli.parent.mkdir(parents=True)
        cli.write_text(FAKE_CLI.replace("$ENV{MOCK_PROVIDER}", "'firstParty'"))
        cli.chmod(0o700)
        launcher = self.home / "test-launch"
        launcher.write_text(
            f"""#!{sys.executable}
import os, plistlib, sys
op, domain, *rest = sys.argv[1:]
if op == "print":
    sys.exit(domain.count("/") != 1)
if op != "bootstrap":
    sys.exit(1)
with open(rest[0], "rb") as f:
    job = plistlib.load(f)
os.chdir(job["WorkingDirectory"])
args = job["ProgramArguments"][2:]
assert args[0] == "/usr/bin/perl" and args[1].endswith("/worker.pl")
os.execv(args[0], args)
"""
        )
        launcher.chmod(0o700)
        ctl = (
            (transport._LIB / "control.pl")
            .read_text()
            .replace("/bin/launchctl", str(launcher))
        )
        worker = (
            (transport._LIB / "worker.pl")
            .read_text()
            .replace("my $cli=find_cli();", f"my $cli='{cli}';")
        )
        self.assertNotIn("launchctl", ctl)
        self.assertIn(f"my $cli='{cli}';", worker)
        (self.home / "control.pl").write_text(ctl)
        (self.home / "worker.pl").write_text(worker)
        self.enterContext(patch.object(transport, "_LIB", self.home))
        self.stubbed = True

        health = self.local.doctor()
        self.assertEqual((health["authState"], health["plan"]), ("official", "Max"))
        self.assertTrue(health["models"])
        self.assertNotIn("FAKE_AUTH_MARKER", str(health))
        base = self.home / "base"
        base.mkdir()
        msg = {"type": "user", "message": {"role": "user", "content": "测试"}}
        for i, flag in enumerate(("--session-id", "--resume")):
            jid = uuid.uuid4().hex
            (base / "source.txt").write_text(str(i))
            options = {"mode": "edit", "resume": bool(i)}
            result = self.local.dispatch(jid, self.sid, base, msg, options)
            self.assertEqual(result, "starting")
            state, _, events = self.local.poll(jid, 0)
            self.assertEqual(state, "ok")
            self.assertEqual(events[-1]["session_id"], str(uuid.UUID(self.sid)))
            self.assertIn(
                flag,
                json.loads((self.home / "calls").read_text().splitlines()[i])["argv"],
            )
            output = self.home / f"received-{i}"
            self.local.download(jid, output)
            self.assertEqual((output / "source.txt").read_text(), str(i))
            self.assertEqual((output / "added.txt").read_text(), "made by test\n")
            self.assertFalse((base / "added.txt").exists())
            self.local.cleanup(jid)

    def test_real_private_install_upload_and_cancel_without_launching(self):
        with patch.dict(os.environ, ANTHROPIC_API_KEY="fixture"):
            self.assertEqual(self.local.poll(self.jid, 0), ("missing", 0, []))
        installed = self.root / "lib" / self.local._installed
        self.assertEqual(
            {p.name for p in installed.iterdir()}, {"control.pl", "worker.pl"}
        )
        base = self.home / "base"
        base.mkdir()
        (base / "模型").write_text("示例")
        attempt = uuid.uuid4().hex
        self.assertEqual(
            self.local._state("prepare", self.jid, self.sid, attempt, self.sid),
            "upload",
        )
        staging = self.root / "uploads" / f"{self.jid}-{attempt}" / "base"
        self.local._sync(str(base) + "/", str(staging) + "/")
        self.assertEqual(transport._tree_digest(base), transport._tree_digest(staging))
        self.assertEqual(self.local.cancel(self.jid), "cancelled")
        self.assertEqual(self.local.poll(self.jid, 0)[0], "cancelled")
        self.local.cleanup(self.jid)
        self.assertFalse(staging.exists())

    def test_local_history_and_result_download_do_not_use_ssh(self):
        native = str(uuid.UUID(self.sid))
        folder = self.home / ".claude/projects/sample"
        folder.mkdir(parents=True)
        row = dict(
            type="user",
            cwd=str(folder),
            sessionId=native,
            message={"role": "user", "content": "示例对话"},
        )
        (folder / f"{native}.jsonl").write_text(json.dumps(row) + "\n")
        self.assertEqual(self.local.discover_sessions()[0]["native"], native)
        self.assertEqual(self.local.read_history(native)[0]["text"], "示例对话")
        self.assertFalse(self.root.exists())
        job = self.root / "jobs" / self.jid
        (job / "result").mkdir(parents=True)
        (job / "status").write_text("ok\n")
        (job / "result" / "record").write_text("copy")
        output = self.home / "download"
        self.local.download(self.jid, output)
        self.assertEqual((output / "record").read_text(), "copy")
        self.local.cleanup(self.jid)
        self.assertFalse(job.exists())

    def test_local_mcp_replaces_stale_private_socket_without_ssh(self):
        configured = f"/tmp/liny-{self.jid}/mcp.sock"
        endpoint = str(self.home / "hub.sock")
        tunnel = mcp_tunnel.Tunnel(self.local, self.jid, endpoint)
        self.addCleanup(tunnel.close)
        for message in (b"first", b"second"):
            with socket.socket(socket.AF_UNIX) as worker:
                worker.bind(endpoint)
                worker.listen(1)
                worker.settimeout(1.0)
                tunnel.ensure()
                tunnel.ensure()
                with socket.socket(socket.AF_UNIX) as peer:
                    peer.connect(configured)
                    peer.sendall(message)
                    with worker.accept()[0] as connection:
                        self.assertEqual(connection.recv(10), message)
            if message == b"first":
                os.unlink(endpoint)
        tunnel.close()
        self.assertFalse(Path(configured).parent.exists())
        self.assertTrue(Path(endpoint).is_socket())


if __name__ == "__main__":
    unittest.main()
