"""Steering is an input to one live job, never a second run or a new snapshot."""

import json
from collections import defaultdict
from threading import Event
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, LegacyProbe as Probe, block_call, init, result, stream, uid


class InteractiveMini(FakeMini):
    def __init__(self):
        super().__init__()
        self.receipts = {}
        self.deferred = set()
        self.reject = set()
        self.disconnect = set()
        self.calls = []
        self.received = defaultdict(Event)

    def steer(self, jid, mid, message):
        self.calls.append(mid)
        if mid in self.reject:
            return False
        if mid not in self.receipts:
            self.receipts[mid] = jid, message
            self.received[mid].set()
            if mid not in self.deferred:
                self.frames[jid].append(
                    ("running", 200 + len(self.receipts), [ack(mid)])
                )
        if mid in self.disconnect:
            self.disconnect.remove(mid)
            raise self.Offline("lost receipt")
        return True

    def poll(self, jid, offset):
        if not self.frames[jid] and jid not in self.cancelled:
            return "running", offset, []
        return super().poll(jid, offset)


def ack(mid, accepted=True):
    return {"type": "steer_ack", "id": mid, "accepted": accepted}


def states(t):
    return [(b["id"], b["state"]) for b in t["blocks"] if b["kind"] == "steer"]


class SteeringTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.project = self.root / "sample"
        self.project.mkdir()
        self.sid = uid()
        self.remote = InteractiveMini()
        self.start()

    def start(self):
        self.engine = Probe(self.root / "store", self.remote)
        self.addCleanup(self.engine.stop)

    def message(self, **kw):
        return (
            dict(
                op="send",
                sid=self.sid,
                jid=uid(),
                prompt="测试",
                project=str(self.project),
                mode="ask",
            )
            | kw
        )

    def run_first(self, **kw):
        first = self.message(**kw)
        self.remote.frames[first["jid"]].append(("running", 100, [init(self.sid)]))
        self.engine.command(first)
        self.engine.event(first["jid"], "run", lambda t: t["canSteer"])
        return first["jid"]

    def finish(self, jid):
        self.remote.frames[jid].append(("ok", 900, [result(self.sid)]))
        self.engine.event(jid, "done")

    def test_every_provider_can_steer_its_member_and_preserve_the_queue(self):
        providers = ["claude", "codex", "agy", "grok", "deepseek"]
        self.engine.configure_agents(dict(enabled=providers, deepseekKey="synthetic"))
        for provider in providers:
            with self.subTest(provider=provider):
                self.sid = uid()
                if provider != "claude":
                    self.engine.runners = self.remote = InteractiveMini()
                participant = dict(provider=provider, botID=uid())
                jid = self.run_first(**participant, groupID=uid(), assignment="分工")
                self.assertTrue(self.remote.jobs[jid]["options"]["steer"])
                change = self.message(**participant, steerTo=jid)
                promoted = self.message(**participant)
                queued = self.message(**participant)
                for msg in (change, promoted, queued):
                    self.engine.command(msg)
                self.engine.command(dict(op="promote", jid=promoted["jid"], steerTo=jid))
                expected = [(m["jid"], "sent") for m in (change, promoted)]
                self.engine.event(jid, "run", lambda t: states(t) == expected)
                self.assertEqual(self.remote.attempts, [jid])
                self.finish(jid)
                self.finish(queued["jid"])
                self.engine.idle()
                self.assertEqual(self.remote.attempts, [jid, queued["jid"]])

    def test_promote_one_and_keep_other_queue_entries_in_order(self):
        jid = self.run_first()
        before, promoted, after = [self.message() for _ in range(3)]
        for msg in (before, promoted, after):
            self.engine.command(msg)
        mid = promoted["jid"]
        cmd = {"op": "promote", "jid": mid, "steerTo": jid}
        self.engine.command(cmd)
        self.engine.command(cmd)
        self.engine.command(promoted)
        self.engine.event(jid, "run", lambda t: states(t) == [(mid, "sent")])
        self.assertEqual(self.remote.attempts, [jid])
        self.assertEqual(self.remote.calls, [mid])
        self.assertNotIn(mid, self.engine.turns)
        for task in (jid, before["jid"], after["jid"]):
            self.finish(task)
        self.engine.idle()
        self.assertEqual(self.remote.attempts, [jid, before["jid"], after["jid"]])
        self.assertTrue(self.remote.jobs[jid]["options"]["steer"])

    def test_direct_and_promoted_steers_keep_their_own_memory_snapshots(self):
        original = dict(id=uid(), title="约定", body="主卡原版", revision=1, sourceSID=uid(), sourceJID=uid())
        jid = self.run_first(memoryRefs=[original])
        for rev, marker in ((2, "即时引导新版"), (3, "排队引导新版")):
            note = dict(original, revision=rev, body=marker)
            msg = self.message(memoryRefs=[note])
            mid = msg["jid"]
            if rev == 2:
                msg["steerTo"] = jid
            self.engine.command(msg)
            if rev == 3:
                self.engine.command(dict(op="promote", jid=mid, steerTo=jid))
            self.engine.event(jid, where=lambda t: (mid, "sent") in states(t))
            parent = self.engine.turns[jid]
            card = next(b for b in parent["blocks"] if b["id"] == mid)
            self.assertEqual(card["memoryRefs"], [note])
            self.assertEqual(parent["memoryRefs"], [original])
            parts = self.remote.receipts[mid][1]["message"]["content"]
            self.assertEqual(parts[-1]["text"], msg["prompt"])
            self.assertIn(marker, parts[0]["text"])
            self.assertNotIn(original["body"], parts[0]["text"])
        self.finish(jid)
        self.engine.idle()
        self.assertEqual(self.remote.attempts, [jid])

    def test_input_during_upload_reconnect_and_stream_text(self):
        first = self.message()
        jid = first["jid"]
        file = self.project / "notes.txt"
        file.write_text("中文附件")
        attachment = {"kind": "file", "id": uid(), "path": str(file), "name": file.name}
        follow = self.message(steerTo=jid, attachments=[attachment], prompt="只改颜色")
        mid = follow["jid"]
        self.remote.disconnect.add(mid)
        with block_call(self.remote, "dispatch") as started:
            self.engine.command(first)
            self.assertTrue(started.wait(4))
            self.engine.command(follow)
            self.assertFalse(self.remote.calls)
        self.engine.event(jid, "run", lambda t: states(t) == [(mid, "sent")])
        self.assertEqual(self.remote.calls, [mid, mid])
        self.assertEqual(len(self.remote.receipts), 1)
        owner, frame = self.remote.receipts[mid]
        self.assertEqual(owner, jid)
        parts = frame["message"]["content"]
        self.assertIn("中文附件", parts[0]["text"])
        self.assertEqual(parts[-1]["text"], "只改颜色")

        def text(value):
            return stream(
                "content_block_delta",
                index=0,
                delta={"type": "text_delta", "text": value},
            )

        self.remote.frames[jid].append(
            ("running", 300, [stream("message_start"), text("开头")])
        )
        self.engine.event(
            jid,
            where=lambda t: t["blocks"][-1]["body"] == "开头" if t["blocks"] else False,
        )
        more = self.message(steerTo=jid)
        self.engine.command(more)
        self.engine.event(jid, where=lambda t: (more["jid"], "sent") in states(t))
        self.remote.frames[jid].append(("running", 400, [text("结尾")]))
        self.finish(jid)
        self.assertIn("开头结尾", [b["body"] for b in self.engine.turns[jid]["blocks"]])
        self.assertEqual(self.remote.attempts, [jid])

    def test_restart_between_promotion_and_receipt_ignores_stale_queue_file(self):
        jid = self.run_first()
        msg = self.message()
        mid = msg["jid"]
        self.remote.deferred.add(mid)
        self.engine.command(msg)
        # Simulate interruption after the parent checkpoint, before queue deletion.
        with patch.object(self.engine, "remove_promoted"):
            self.engine.command(dict(op="promote", jid=mid, steerTo=jid))
        self.assertTrue(self.remote.received[mid].wait(5))
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.command(msg)
        self.remote.frames[jid].append(("running", 500, [ack(mid), ack(mid)]))
        self.finish(jid)
        self.engine.idle()
        self.assertNotIn(mid, self.engine.turns)
        self.assertEqual(self.remote.attempts, [jid])
        record = json.loads(
            (self.root / "store" / "Runs" / jid / "turn.json").read_text()
        )
        self.assertEqual(states(record), [(mid, "sent")])
        self.assertEqual(record["phase"], "done")

    def test_rejected_unconfirmed_and_missing_attachment_do_not_fail_parent(self):
        jid = self.run_first()
        bad = {
            "kind": "file",
            "id": uid(),
            "name": "missing",
            "path": str(self.project / "missing"),
        }
        early, rejected, missing, unknown = [
            self.message(steerTo=jid) for _ in range(4)
        ]
        missing["attachments"] = [bad]
        self.remote.reject.add(early["jid"])
        self.remote.deferred.update((rejected["jid"], unknown["jid"]))
        for msg in (early, rejected, missing, unknown):
            self.engine.command(msg)
        self.assertTrue(self.remote.received[unknown["jid"]].wait(5))
        self.remote.frames[jid].append(("running", 600, [ack(rejected["jid"], False)]))
        self.finish(jid)
        self.engine.idle()
        self.assertEqual(self.remote.attempts, [jid])
        self.assertEqual([s for _, s in states(self.engine.turns[jid])], ["error"] * 4)
        self.assertNotIn(missing["jid"], self.remote.calls)
        with self.assertRaises(ValueError):
            self.engine.command(self.message(steerTo=jid))

    def test_mismatched_target_and_stop_never_retarget(self):
        jid = self.run_first()
        for changes in (
            dict(sid=uid()),
            dict(botID=uid()),
            dict(provider="codex"),
            dict(model="different-model"),
            dict(groupID=uid()),
            dict(assignment="独立任务"),
        ):
            with self.assertRaises(ValueError):
                self.engine.command(self.message(steerTo=jid, **changes))
        child = self.message(steerTo=jid)
        self.remote.deferred.add(child["jid"])
        self.engine.command(child)
        self.engine.command(dict(op="cancel", jid=jid))
        self.engine.idle()
        self.assertEqual(self.engine.turns[jid]["phase"], "cancelled")
        self.assertEqual(states(self.engine.turns[jid]), [(child["jid"], "error")])
        self.assertEqual(self.remote.attempts, [jid])
