"""Run the active-turn controller and rsync entirely inside a synthetic HOME."""

from __future__ import annotations

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import transport

t = transport.for_target("offline.invalid")


@unittest.skipUnless(sys.platform == "darwin", "macOS controller and rsync")
class LiveSnapshotTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Liny 工作副本 ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.jid, self.sid = uuid.uuid4().hex, uuid.uuid4().hex
        root = self.home / transport._REMOTE
        self.job = root / "jobs" / self.jid
        (self.job / "started").mkdir(parents=True)
        self.options()
        self.session = root / "sessions" / self.sid
        self.workspace = self.session / "workspace"
        self.workspace.mkdir(parents=True)
        self.current = self.session / "current"
        self.current.write_text(self.jid + "\n")
        self.guard = (self.session / "lock").open("a")
        self.addCleanup(self.guard.close)
        fcntl.flock(self.guard, fcntl.LOCK_EX)
        self.base = self.home / "stage/base"
        self.base.mkdir(parents=True)
        self.dest = self.home / "local/copy"
        self.dest.parent.mkdir()
        (self.base / "source").write_text("old")
        (self.workspace / "source").write_text("new")
        self.local_sync = t._sync
        self.enterContext(
            patch.object(t, "_ssh", side_effect=AssertionError("offline"))
        )
        self.calls = self.enterContext(
            patch.object(t, "_call", side_effect=self.control)
        )
        self.sync = self.enterContext(
            patch.object(t, "_sync", side_effect=self.receive)
        )

    def options(self, **changes):
        cfg = dict(sid=self.sid, mode="agent", mcp=True) | changes
        (self.job / "options").write_text(json.dumps(cfg))

    def control(self, op, jid, sid):
        self.assertEqual((op, jid, sid), ("live_check", self.jid, self.sid))
        return subprocess.run(
            ["/usr/bin/perl", transport._LIB / "control.pl", op, jid, sid],
            env={"HOME": str(self.home), "PATH": "/usr/bin:/bin"},
            cwd=self.home,
            capture_output=True,
            timeout=10,
            check=True,
        ).stdout

    def receive(self, src, dst):
        self.assertEqual(
            src, f"{t._HOST}:{transport._REMOTE}/sessions/{self.sid}/workspace/"
        )
        self.assertTrue(Path(dst).is_relative_to(self.dest.parent))
        self.assertFalse(self.dest.exists())
        self.local_sync(str(self.workspace) + "/", dst)

    def snapshot(self):
        return t.live_snapshot(self.jid, self.sid, self.base, self.dest)

    def test_exact_active_tree_and_independent_base(self):
        (self.base / "removed").write_bytes(b"gone")
        (self.workspace / "空目录").mkdir()
        (self.workspace / "链接").symlink_to("source")
        for folder in [self.base, self.workspace]:
            (folder / "工具").write_bytes(b"\0\xff")
            os.utime(folder / "source", (1000000000, 1000000000))
        (self.workspace / "工具").chmod(0o755)
        before = transport._tree_digest(self.base)
        digest = self.snapshot()
        self.assertEqual(digest, transport._tree_digest(self.workspace))
        self.assertEqual(digest, transport._tree_digest(self.dest))
        self.assertEqual(self.calls.call_count, 2)
        self.sync.assert_called_once()
        (self.dest / "工具").write_bytes(b"changed")
        self.assertEqual(transport._tree_digest(self.base), before)
        self.assertEqual(transport._tree_digest(self.workspace), digest)
        self.assertFalse((self.base.parent / "result").exists())
        self.assertFalse((self.job / "result").exists())

    def test_refuses_wrong_session_or_inactive_worker(self):
        for changes in [
            {"sid": uuid.uuid4().hex},
            {"mode": "ask"},
            {"mode": "edit"},
            {"mcp": False},
            {"mcp": "true"},
            {"mcp": 1},
        ]:
            with self.subTest(changes=changes):
                self.options(**changes)
                with self.assertRaisesRegex(RuntimeError, "本轮开发会话"):
                    self.snapshot()
        self.options()
        self.current.write_text(uuid.uuid4().hex)
        with self.assertRaisesRegex(RuntimeError, "本轮开发会话"):
            self.snapshot()
        self.current.write_text(self.jid)
        self.guard.close()
        with self.assertRaisesRegex(RuntimeError, "本轮开发会话"):
            self.snapshot()
        self.sync.assert_not_called()
        self.assertEqual(list(self.dest.parent.iterdir()), [])

    def test_no_publish_on_concurrent_edit(self):
        def edit(src, dst):
            self.receive(src, dst)
            (self.workspace / "source").write_text("changed")

        self.sync.side_effect = edit
        with self.assertRaisesRegex(RuntimeError, "有变化"):
            self.snapshot()
        self.assertEqual(list(self.dest.parent.iterdir()), [])

    def test_private_staging_removed_on_corruption_or_disconnect(self):
        def corrupt(src, dst):
            self.receive(src, dst)
            (Path(dst) / "source").write_text("bad")

        self.sync.side_effect = corrupt
        with self.assertRaisesRegex(RuntimeError, "校验不一致"):
            self.snapshot()
        self.sync.side_effect = t.Offline("断线")
        with self.assertRaises(t.Offline):
            self.snapshot()
        self.assertEqual(list(self.dest.parent.iterdir()), [])

    def test_cancel_during_transfer_even_with_matching_content(self):
        def cancel(src, dst):
            self.receive(src, dst)
            (self.job / "status").write_text("cancelled\n")

        self.sync.side_effect = cancel
        with self.assertRaisesRegex(RuntimeError, "本轮开发会话"):
            self.snapshot()
        self.assertEqual(list(self.dest.parent.iterdir()), [])

    def test_invalid_arguments_leave_local_state_alone(self):
        for dest in (self.base / "bad", self.base.parent / "result", self.dest.parent):
            with self.assertRaises(ValueError):
                t.live_snapshot(self.jid, self.sid, self.base, dest)
        for jid, sid in (("../", self.sid), (self.jid, "invalid")):
            with self.assertRaises(ValueError):
                t.live_snapshot(jid, sid, self.base, self.dest)
        self.calls.assert_not_called()
        self.sync.assert_not_called()
