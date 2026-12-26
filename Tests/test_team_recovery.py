"""Exercise team retries across durable checkpoints with offline runners only."""

from __future__ import annotations

from contextlib import ExitStack
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, block_call, engine, init, result, uid
from test_engine_agents import FakeLocal


class TeamRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(
            self.enterContext(TemporaryDirectory(prefix="Liny 接力恢复 "))
        ).resolve()
        self.project = self.root / "项目"
        self.project.mkdir()
        (self.project / "one.txt").write_text("original\n")
        self.group = uid()
        self.mini = FakeMini()
        self.local = FakeLocal()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.local)
        )
        self.start()

    def start(self):
        self.client = Probe(self.root / "记录", self.mini)
        self.addCleanup(self.client.stop)

    def restart(self):
        self.client.stop()
        self.start()
        self.client.restore()

    def request(self, provider, *inputs, flow="relay", **fields):
        msg = dict(
            op="send",
            project=str(self.project),
            provider=provider,
            sid=uid(),
            jid=uid(),
            prompt="检查交付",
            mode="ask",
        )
        if flow:
            msg.update(groupID=self.group, teamFlow=flow, teamInputs=list(inputs))
        return msg | fields

    def send(self, msg, *, hold=False):
        jid = msg["jid"]
        if hold:
            runner = self.mini if msg["provider"] == "claude" else self.local
            runner.hold_from[jid] = 0
        self.client.command(msg)
        return jid

    def test_restore_preserves_running_queued_and_waiting_retry_order(self):
        source = self.send(self.request("codex"))
        attempt = self.request("agy", source)
        sid = attempt["sid"]
        failure = dict(type="result", is_error=True, result="模拟执行失败")
        self.local.frames[attempt["jid"]].append(
            ("interrupted", 200, [init(sid), failure])
        )
        failed = self.send(attempt)
        self.client.idle()
        self.assertEqual(self.client.turns[failed]["phase"], "error")

        running = self.send(self.request("agy", flow=None, sid=sid), hold=True)
        self.client.event(running, "run")
        queued = self.send(self.request("agy", flow=None, sid=sid))
        retry = dict(attempt, jid=uid())
        waiting = self.send(retry)

        def order():
            return [(t["jid"], t["phase"]) for t in self.client.queues[sid]]

        expected = [(running, "run"), (queued, "queued"), (waiting, "waiting")]
        self.assertEqual(order(), expected)
        self.restart()
        self.client.command(retry)  # The client may replay an unacknowledged send.
        self.assertEqual(order(), expected)
        del self.local.hold_from[running]
        self.client.idle()
        self.assertEqual(
            self.local.attempts, [source, failed, running, queued, waiting]
        )
        for jid, _ in expected:
            self.assertEqual(self.client.turns[jid]["phase"], "done")

    def test_recover_same_job_and_resummarize_without_rewriting_old_summary(self):
        author = self.request("claude", flow="synthesis", mode="edit", auto=False)
        jid = author["jid"]
        self.mini.edits[jid]["one.txt"] = b"recovered-change\n"
        self.mini.fail_download[jid].append(RuntimeError("模拟文件收取失败"))
        self.send(author)
        other = self.send(self.request("agy", flow="synthesis"))
        summary = self.request("codex", jid, other, flow="synthesis")
        old = self.send(summary)
        self.client.idle()
        self.assertTrue(self.client.turns[jid]["recoverable"])
        self.assertEqual(self.client.turns[old]["teamMissing"], [jid])

        self.restart()
        self.client.command(dict(op="recover", jid=jid))
        self.client.idle()
        self.assertEqual(self.client.turns[jid]["phase"], "done")
        self.assertEqual(self.client.turns[jid]["merge"], "preview")
        self.restart()
        new = self.send(dict(summary, jid=uid()))
        self.client.idle()
        self.assertEqual(self.mini.attempts, [jid])
        self.assertEqual(self.mini.downloads, [jid, jid])
        self.assertEqual(self.local.attempts, [other, old, new])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")
        for key in (old, new):
            self.assertEqual(self.client.turns[key]["phase"], "done")
            self.assertEqual(self.client.turns[key]["teamInputs"], [jid, other])
        self.assertEqual(self.client.turns[old]["teamMissing"], [jid])
        self.assertEqual(self.client.turns[new]["teamMissing"], [])
        self.assertNotIn("+recovered-change", self.client.turns[old]["_teamBrief"])
        self.assertIn("+recovered-change", self.client.turns[new]["_teamBrief"])

    def test_stop_while_assembling_handoff_never_dispatches(self):
        source = self.send(self.request("codex"))
        self.client.idle()
        with block_call(engine.frames, "user_frame") as assembling:
            child = self.send(self.request("claude", source))
            self.assertTrue(assembling.wait(5))
            self.client.event(child, "upload")
            self.client.command(dict(op="cancel", jid=child))
            self.client.event(child, "stopping")
        self.client.idle()
        self.assertEqual(self.client.turns[child]["phase"], "cancelled")
        self.assertFalse(self.mini.attempts or self.mini.cancellations)

    def test_stop_cannot_split_final_check_and_upload_commit(self):
        source = self.send(self.request("codex"))
        self.client.idle()
        request = self.request("claude", source)
        child = request["jid"]
        self.mini.hold_upload.add(child)
        # Intercept only the last provider check, after the frame was built.
        with ExitStack() as commit:
            with block_call(engine.frames, "user_frame") as assembling:
                self.send(request)
                self.assertTrue(assembling.wait(5))
                checking = commit.enter_context(
                    block_call(self.client, "require_enabled")
                )
            self.assertTrue(checking.wait(5))
            # A concurrent Stop may not observe an uncommitted _attempted here.
            acquired = self.client.stateLock.acquire(blocking=False)
            if acquired:
                self.client.stateLock.release()
            self.assertFalse(acquired)
        self.assertTrue(self.mini.upload_started.wait(5))
        self.client.command(dict(op="cancel", jid=child))
        self.client.idle()
        self.assertEqual(self.client.turns[child]["phase"], "cancelled")
        self.assertEqual(self.mini.attempts, [child])
        self.assertEqual(set(self.mini.cancellations), {child})
        self.assertFalse(self.mini.downloads)

    def test_only_new_guidance_attachment_ids_survive_as_inherited(self):
        def attachment(name):
            path = self.root / name
            path.write_text(name)
            return dict(id=uid(), kind="file", name=name, path=str(path))

        original = attachment("共同资料.txt")
        extra = attachment("补充资料.txt")
        forwarded = threading.Event()

        def steer(jid, mid, frame):
            forwarded.set()
            return True

        self.local.steer = steer
        source = self.request("codex", attachments=[original])
        first = self.send(source, hold=True)
        self.client.event(first, "run", lambda t: t["canSteer"])
        child = self.send(self.request("claude", first, attachments=[original]))
        self.client.event(child, "waiting")
        sid = source["sid"]
        mid = self.send(
            self.request(
                "codex",
                flow=None,
                sid=sid,
                steerTo=first,
                attachments=[original, extra],
            )
        )
        self.assertTrue(forwarded.wait(5))
        ack = dict(type="steer_ack", id=mid, accepted=True)
        self.local.frames[first].append(("ok", 500, [init(sid), ack, result(sid)]))
        del self.local.hold_from[first]
        self.client.idle()
        self.restart()
        self.client.idle()
        self.client.event(
            child, "done", lambda t: t.get("teamInherited") == [extra["id"]]
        )
        self.assertEqual(self.client.turns[first]["attachments"], [original])
        self.assertEqual(self.client.turns[child]["attachments"], [original, extra])
        self.assertEqual(self.mini.attempts, [child])
        self.assertEqual(self.local.attempts, [first])

        other = self.root / "另一项目"
        other.mkdir()
        with self.assertRaises(ValueError):
            self.send(self.request("agy", first, project=str(other)))
        self.assertEqual(self.local.attempts, [first])


if __name__ == "__main__":
    unittest.main()
