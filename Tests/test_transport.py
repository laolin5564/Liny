"""Offline MiniCode transport regressions. Never connects to a real machine."""

from __future__ import annotations

import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import transport

t = transport.for_target("offline.invalid")


def frame(text="hello"):
    return {
        "type": "user",
        "message": {"role": "user", "content": [{"type": "text", "text": text}]},
    }


class TransportTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="MiniCode transport 消息 ")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.jid = uuid.uuid4().hex
        self.sid = uuid.uuid4().hex
        self.base = self.tmp / "base"
        self.base.mkdir()
        self.result = self.tmp / "result"
        # Catch any unexpected attempt to contact the real machine.
        self.no_ssh = patch.object(
            t, "_ssh", side_effect=AssertionError("offline test")
        )
        self.no_ssh.start()
        self.addCleanup(self.no_ssh.stop)

    def test_invalid_identifiers_and_offsets(self):
        for value in ("", "a" * 32 + ";echo", "A" * 32, "../" + self.jid, None):
            with self.subTest(value=value), self.assertRaises(ValueError):
                t.poll(value, 0)
        for value in (-1, 3.0, True, None, "1"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                t.poll(self.jid, value)

    def test_install_only_expected_files_and_refresh(self):
        with (
            patch.object(t, "_installed", ""),
            patch.object(t, "_ssh", return_value=b"") as ssh,
        ):
            key = t._install()
            self.assertEqual(t._install(), key)
            self.assertEqual(ssh.call_count, 1)
            _, data = ssh.call_args.args
            with tarfile.open(mode="r:gz", fileobj=io.BytesIO(data)) as archive:
                self.assertEqual(archive.getnames(), ["control.pl", "worker.pl"])
                for item in archive:
                    self.assertEqual(item.mode, 0o600)
                    self.assertEqual(
                        archive.extractfile(item).read(),
                        (transport._LIB / item.name).read_bytes(),
                    )
            ssh.side_effect = [b"restore_worker\n", b"", b"missing 0\n"]
            self.assertEqual(t.poll(self.jid, 0), ("missing", 0, []))
            self.assertEqual(ssh.call_count, 4)

    def test_message_image_and_no_user_content_in_argv(self):
        msg = frame("带 引号的两行\n第二行 $HOME; 123")
        msg["message"]["content"].insert(
            0,
            {
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": "image/png",
                    "data": "YXJiaXRyYXJ5",
                },
            },
        )
        options = {
            "mode": "agent",
            "model": "opus[1m]",
            "effort": "max",
            "resume": True,
        }
        with (
            patch.object(t, "_installed", "d" * 24),
            patch.object(t, "_ssh", side_effect=[b"upload\n", b"starting\n"]) as ssh,
            patch.object(t, "_sync") as sync,
        ):
            self.assertEqual(
                t.dispatch(self.jid, self.sid, self.base, msg, options), "starting"
            )
            self.assertEqual(sync.call_count, 1)
            command, payload = ssh.call_args.args
            self.assertNotIn("YXJiaXRyYXJ5", command)
            self.assertNotIn("第二行", command)
            cfg, received = map(json.loads, payload.splitlines())
            self.assertEqual(cfg, dict(options, sid=self.sid))
            self.assertEqual(received, msg)
        for wrong in ({"model": "--model"}, {"mode": "bad"}, {"effort": "ultra"}):
            with self.assertRaises(ValueError):
                t.dispatch(self.jid, self.sid, self.base, msg, wrong)
        with self.assertRaises(ValueError):
            t.dispatch(self.jid, self.sid, self.base, {"type": "system"}, {})

    def test_dispatch_retry_after_ack_loss_never_resends_prompt(self):
        with (
            patch.object(
                t, "_state", side_effect=["upload", t.Offline("断线"), "running"]
            ) as state,
            patch.object(t, "_sync") as sync,
        ):
            with self.assertRaises(t.Offline):
                t.dispatch(self.jid, self.sid, self.base, frame(), {})
            self.assertEqual(
                t.dispatch(self.jid, self.sid, self.base, frame(), {}), "running"
            )
            self.assertEqual(
                [c.args[0] for c in state.call_args_list],
                ["prepare", "start", "prepare"],
            )
            self.assertEqual(sync.call_count, 1)

    def test_stale_basis_retries_without_losing_identity(self):
        with (
            patch.object(
                t, "_state", side_effect=["upload", "fresh_copy", "starting"]
            ) as state,
            patch.object(t, "_sync") as sync,
        ):
            self.assertEqual(
                t.dispatch(self.jid, self.sid, self.base, frame(), {}), "starting"
            )
            self.assertEqual(sync.call_count, 2)
            self.assertEqual(state.call_args_list[1], state.call_args_list[2])

    def test_cancel_racing_upload(self):
        with (
            patch.object(t, "_state", side_effect=["upload", "removed", "cancelled"]),
            patch.object(t, "_sync", side_effect=RuntimeError("transfer failed")),
        ):
            self.assertEqual(
                t.dispatch(self.jid, self.sid, self.base, frame(), {}), "cancelled"
            )

    def test_doctor_reports_gui_worker_result(self):
        with patch.object(
            t,
            "_call",
            side_effect=[b"ok 2.1.358\n", b"wrong_auth 2.1.358\n", t.Offline("离线")],
        ):
            d = t.doctor()
            self.assertTrue(d["online"] and d["auth"])
            self.assertEqual(d["version"], "2.1.358")
            self.assertEqual((d["plan"], d["models"]), ("", []))
            d = t.doctor()
            self.assertTrue(d["online"])
            self.assertFalse(d["auth"])
            self.assertEqual((d["plan"], d["models"]), ("", []))
            d = t.doctor()
            self.assertFalse(d["online"] or d["auth"])
            self.assertEqual((d["plan"], d["models"]), ("", []))

    def test_doctor_only_forwards_authenticated_model_metadata(self):
        fable = {
            "id": "claude-fable-5-2",
            "alias": "fable",
            "title": "Fable 5.2",
            "efforts": ["low", "medium", "high", "xhigh", "max"],
        }
        marker = "NOT_FOR_CLIENT"
        rows = [
            dict(fable, description=marker, efforts=fable["efforts"] + ["max", marker]),
            dict(fable, id="wrong"),
            dict(fable, title=marker),
            dict(fable, alias=None),
            marker,
            None,
        ]
        info = json.dumps({"plan": "Pro", "models": rows, "account": marker}).encode()
        with patch.object(
            t,
            "_call",
            side_effect=[b"ok 2.1.358\n" + info, b"wrong_auth 2.1.358\n" + info],
        ):
            d = t.doctor()
            self.assertTrue(d["online"] and d["auth"])
            self.assertEqual(d["plan"], "Pro")
            self.assertIn("Claude Pro", d["message"])
            self.assertEqual(d["models"], [fable])
            self.assertNotIn(marker, str(d))
            d = t.doctor()
            self.assertFalse(d["auth"])
            self.assertEqual((d["plan"], d["models"]), ("", []))

    def test_incomplete_model_metadata_does_not_break_login(self):
        for data, plan in [
            (b"{", ""),
            (b"\xff", ""),
            (b"[]", ""),
            (b"null", ""),
            (b'{"plan":"Team","models":null}', "Team"),
            (b'{"plan":"Enterprise","models":[{}]}', "Enterprise"),
            (b'{"plan":"NOT_FOR_CLIENT"}', ""),
        ]:
            with (
                self.subTest(data=data),
                patch.object(t, "_call", return_value=b"ok 2.1.358\n" + data),
            ):
                d = t.doctor()
                self.assertTrue(d["online"] and d["auth"])
                self.assertEqual((d["plan"], d["models"]), (plan, []))
                self.assertNotIn("NOT_FOR_CLIENT", str(d))

    def test_transport_errors_do_not_echo_stderr(self):
        for err, code, cls in [
            ("Connection reset by peer", 255, t.Offline),
            ("lost", 12, t.Offline),
            ("Host key verification failed", 255, RuntimeError),
            ("Permission denied (publickey)", 255, RuntimeError),
            ("invalid_offset", 255, RuntimeError),
            ("No space left on device", 11, RuntimeError),
        ]:
            reply = subprocess.CompletedProcess(
                [], code, stdout=b"", stderr=(err + "\nSENSITIVE_INPUT").encode()
            )
            with (
                self.subTest(err=err),
                patch.object(transport.subprocess, "run", return_value=reply),
            ):
                with self.assertRaises(cls) as exc:
                    transport._run(["/usr/bin/rsync"])
                self.assertNotIn("SENSITIVE_INPUT", str(exc.exception))

    def test_local_controller_failure_does_not_trigger_ssh_retries(self):
        for command, code in [("/bin/sh", 255), ("/usr/bin/rsync", 12)]:
            reply = subprocess.CompletedProcess([], code, b"", b"SENSITIVE_INPUT")
            with patch.object(transport.subprocess, "run", return_value=reply):
                with self.assertRaises(RuntimeError) as exc:
                    transport._run([command], home=self.tmp)
                self.assertNotIn("SENSITIVE_INPUT", str(exc.exception))
                self.assertNotIn("SSH", str(exc.exception))

    def test_poll_byte_offsets_and_truncation(self):
        line = json.dumps(frame("中文 🍋"), ensure_ascii=False).encode() + b"\n"
        start = 17000
        end = start + len(line)
        with patch.object(
            t,
            "_call",
            side_effect=[
                f"running {end}\n".encode() + line,
                f"ok {end}\n".encode(),
                f"ok {end}\n".encode() + line[:-1],
                b"ok 5\noops\n",
            ],
        ):
            self.assertEqual(
                t.poll(self.jid, start), ("running", end, [frame("中文 🍋")])
            )
            self.assertEqual(t.poll(self.jid, end), ("ok", end, []))
            with self.assertRaises(t.Offline):
                t.poll(self.jid, start)
            with self.assertRaises(RuntimeError):
                t.poll(self.jid, 0)

    def test_project_key_opaque_and_shared(self):
        self.assertEqual(transport._project_key(self.base, self.sid), self.sid)
        (self.tmp / "capture.json").write_text(json.dumps({"root": "/项目/私有目录"}))
        key = transport._project_key(self.base, self.sid)
        self.assertRegex(key, "^[0-9a-f]{32}$")
        self.assertNotEqual(key, self.sid)
        self.assertEqual(transport._project_key(self.base, uuid.uuid4().hex), key)

    def test_digest_covers_content_mode_links_directories(self):
        signatures = {transport._tree_digest(self.base)}
        f = self.base / "源 文件"
        f.write_text("old")
        signatures.add(transport._tree_digest(self.base))
        f.write_text("new")
        signatures.add(transport._tree_digest(self.base))
        f.chmod(0o755)
        signatures.add(transport._tree_digest(self.base))
        (self.base / "alias").symlink_to(f.name)
        signatures.add(transport._tree_digest(self.base))
        (self.base / "empty").mkdir()
        signatures.add(transport._tree_digest(self.base))
        self.assertEqual(len(signatures), 6)
        (self.base / "escape").symlink_to("../../outside")
        with self.assertRaisesRegex(ValueError, "链接"):
            transport._tree_digest(self.base)

    def test_only_complete_verified_directory_published(self):
        dest = self.result
        src = self.tmp / "fixture"
        (src / "nested").mkdir(parents=True)
        (src / "nested" / "source").write_bytes(b"abc")
        (src / "alias").symlink_to("nested/source")
        (self.base / "to delete").write_text("old")
        data = f"ok {transport._tree_digest(src)}\n".encode()
        attempts = []

        def sync(_, where):
            self.assertFalse(dest.exists())
            stage = Path(where)
            attempts.append(stage)
            if len(attempts) == 1:
                (stage / "broken").write_text("bad")
                return
            self.assertEqual(list(stage.iterdir()), [])
            shutil.copytree(src, stage, symlinks=True, dirs_exist_ok=True)

        with (
            patch.object(t, "_call", return_value=data),
            patch.object(t, "_sync", side_effect=sync),
        ):
            t.download(self.jid, dest)
            self.assertEqual(len(attempts), 2)
            self.assertEqual(transport._tree_digest(dest), transport._tree_digest(src))
            with self.assertRaises(ValueError):
                t.download(self.jid, dest)
            self.assertTrue((self.base / "to delete").exists())

    def test_bad_or_interrupted_download_keeps_existing_state(self):
        with patch.object(t, "_call", return_value=b"ok " + b"0" * 64 + b"\n"):
            with patch.object(t, "_sync"), self.assertRaisesRegex(RuntimeError, "校验"):
                t.download(self.jid, self.result)
            with (
                patch.object(t, "_sync", side_effect=t.Offline("断线")),
                self.assertRaises(t.Offline),
            ):
                t.download(self.jid, self.result)
            self.assertFalse(self.result.exists())
            self.assertEqual(list(self.tmp.iterdir()), [self.base])

    @unittest.skipUnless(sys.platform == "darwin", "macOS rsync")
    def test_rsync_preserves_same_size_timestamp_changes_and_delete(self):
        a = self.base / "file"
        a.write_text("ABCD")
        a.chmod(0o755)
        shutil.copytree(self.base, self.result)
        b = self.result / "file"
        (self.result / "old").write_text("delete")
        existing = a.stat()
        a.write_text("WXYZ")
        os.utime(a, ns=(existing.st_atime_ns, existing.st_mtime_ns))
        a.chmod(0o644)
        (self.base / "别名").symlink_to("file")
        t._sync(str(self.base) + "/", str(self.result) + "/")
        self.assertEqual(b.read_text(), "WXYZ")
        self.assertFalse((self.result / "old").exists())
        self.assertEqual(
            transport._tree_digest(self.base), transport._tree_digest(self.result)
        )

    def test_cleanup_refuses_active_remote(self):
        with (
            patch.object(t, "_state", return_value="busy"),
            self.assertRaisesRegex(RuntimeError, "尚未结束"),
        ):
            t.cleanup(self.jid)
