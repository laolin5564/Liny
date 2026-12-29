"""A slow member must never keep the finished part of a round from the user."""

import json
import threading
import time
import unittest
from unittest.mock import patch

import test_subagents as base
from test_engine import engine, init, result, uid
from test_subagents import text

late_members = engine.late_members


class LateMemberTests(unittest.TestCase):
    setUp = base.DelegationTests.setUp
    start = base.DelegationTests.start
    send = base.DelegationTests.send
    finish = base.DelegationTests.finish

    def slow_round(self, **kw):
        self.runner.blocked = {"agy"}
        self.runner.answers = {
            "codex": {"fast.txt": b"fast\n"}, "agy": {"slow.txt": b"slow\n"},
        }
        row = self.send("修改样例", mode="edit", members=[
            dict(provider="codex", assignment="修改第一部分", memberID=uid()),
            dict(provider="agy", assignment="修改第二部分", memberID=uid()),
        ], **kw)
        self.assertTrue(self.runner.waiting.wait(4))
        self.engine.event(row["jid"], "run", lambda t: t["blocks"] and t["blocks"][0]["state"] == "ok")
        return row

    def wrap(self, row, **kw):
        self.engine.command(dict(op="crew", action="wrap", jid=row["jid"], requestID=uid()) | kw)

    def moved(self, row):
        self.engine.event(row["jid"], "done")
        return next(t for t in self.engine.turns.values() if t.get("lateFrom") == row["jid"])

    def release(self, rec, reply="慢成员的结论"):
        self.runner.frames[rec["jid"]].append(("ok", 100, [init(rec["sid"]), result(rec["sid"], reply)]))

    def test_finished_work_lands_and_the_slow_job_continues_untouched(self):
        row = self.slow_round()
        slow = dict(row["_children"][1])
        self.wrap(row)
        late = self.moved(row)
        # The first host delivered while the other member was still working.
        self.assertEqual((self.project / "fast.txt").read_text(), "fast\n")
        self.assertFalse((self.project / "slow.txt").exists())
        self.assertEqual([b.get("movedTo") for b in row["blocks"] if b["kind"] == "subagent"], [None, late["jid"]])
        self.assertIn('"later": true', text(self.runner.jobs[row["jid"]]["message"]))
        self.assertEqual(late["phase"], "run")
        self.assertEqual(late["_children"][0]["jid"], slow["jid"])
        # A new message is not queued behind it.
        self.file.write_text("user edit\n")
        other = self.send("解释这个文件")
        self.engine.event(other["jid"], "done")
        self.assertEqual(late["phase"], "run")
        self.release(slow)
        self.engine.idle()
        self.assertEqual(late["phase"], "done", late["error"])
        host = self.runner.jobs[late["jid"]]
        self.assertEqual(host["files"]["fast.txt"], b"fast\n")
        self.assertEqual(host["files"]["slow.txt"], b"slow\n")
        self.assertEqual(host["files"]["one.txt"], b"user edit\n")
        self.assertIn("慢成员的结论", text(host["message"]))
        self.assertEqual((self.project / "slow.txt").read_text(), "slow\n")
        self.assertEqual(self.file.read_text(), "user edit\n")
        self.assertEqual([f["path"] for f in late["files"]], ["slow.txt"])
        self.assertGreater(late["started"], other["started"])
        self.assertEqual(self.runner.attempts.count(slow["jid"]), 1)
        self.assertEqual(self.runner.cancellations, [])
        self.assertFalse((self.engine.stage(late) / late_members.ORIGIN).exists())

    def test_grace_period_releases_without_a_click_but_not_opinions(self):
        with patch.object(late_members, "GRACE", (0, 0)):
            row = self.slow_round()
            late = self.moved(row)
            self.release(late["_children"][0])
            self.engine.idle()
            self.assertEqual(late["phase"], "done")
            self.runner.waiting.clear()
            ask = self.send("分别评审", members=["codex", "agy"])
            self.assertTrue(self.runner.waiting.wait(4))
            self.engine.event(ask["jid"], "run", lambda t: t["blocks"] and t["blocks"][0]["state"] == "ok")
            time.sleep(0.2)
            self.assertEqual(ask["phase"], "run")
            self.runner.blocked.clear()
            self.assertEqual([c["state"] for c in self.finish(ask)], ["ok", "ok"])

    def test_grace_scales_with_the_finished_members(self):
        self.assertEqual(late_members.grace([dict(started=0.1, ended=60)]), 300)
        self.assertEqual(late_members.grace([dict(started=1, ended=1601), dict(ended=9)]), 800)
        self.assertEqual(late_members.grace([dict(started=1, ended=9001)]), 1200)

    def test_restart_after_release_joins_the_same_job(self):
        row = self.slow_round()
        self.wrap(row)
        late = self.moved(row)
        slow = dict(late["_children"][0])
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.release(slow)
        self.engine.idle()
        late = self.engine.turns[late["jid"]]
        self.assertEqual(late["phase"], "done", late["error"])
        self.assertEqual((self.project / "slow.txt").read_text(), "slow\n")
        self.assertEqual(self.runner.attempts.count(slow["jid"]), 1)

    def test_crash_between_the_two_writes_is_completed_on_restart(self):
        row = self.slow_round()
        slow = dict(row["_children"][1])
        with patch.object(late_members, "_move", side_effect=lambda *_: self.engine.close.set()):
            self.wrap(row)
            self.engine.wait(lambda: self.engine.close.is_set())
            self.engine.stop()
        saved = json.loads((self.engine.runs / row["jid"] / "turn.json").read_bytes())
        self.assertEqual(len(saved["_children"]), 2)
        self.start()
        self.engine.restore()
        self.release(slow)
        self.engine.idle()
        row = self.engine.turns[row["jid"]]
        late = next(t for t in self.engine.turns.values() if t.get("lateFrom"))
        self.assertEqual([row["phase"], late["phase"]], ["done", "done"], late["error"])
        self.assertEqual(len(row["_children"]), 1)
        self.assertEqual((self.project / "slow.txt").read_text(), "slow\n")
        self.assertEqual(self.runner.attempts.count(slow["jid"]), 1)

    def test_dependents_move_together_and_mixed_ones_go_to_the_later_host(self):
        fast, slow, follow, mixed = uid(), uid(), uid(), uid()
        self.runner.blocked = {"agy"}
        self.runner.answers = {"agy": {"slow.txt": b"slow\n"}, "grok": {"follow.txt": b"follow\n"}}
        row = self.send("修改样例", mode="edit", members=[
            dict(provider="codex", memberID=fast, assignment="修改甲"),
            dict(provider="agy", memberID=slow, assignment="修改乙"),
            dict(provider="grok", memberID=follow, assignment="修改丙", dependencies=[slow]),
            dict(provider="claude", memberID=mixed, assignment="修改丁", dependencies=[fast, slow]),
        ])
        self.assertTrue(self.runner.waiting.wait(4))
        self.engine.event(row["jid"], "run", lambda t: t["blocks"] and t["blocks"][0]["state"] == "ok")
        self.wrap(row)
        late = self.moved(row)
        self.assertEqual([r["member"]["memberID"] for r in late["_children"]], [slow, follow])
        self.release(late["_children"][0])
        self.engine.idle()
        self.assertEqual(late["phase"], "done", late["error"])
        self.assertEqual((self.project / "follow.txt").read_text(), "follow\n")
        worker = text(self.runner.jobs[late["_children"][1]["jid"]]["message"])
        self.assertIn("修改样例", worker)
        self.assertIn("修改丁", text(self.runner.jobs[late["jid"]]["message"]))

    def test_stopping_the_later_round_and_invalid_requests(self):
        row = self.slow_round()
        self.wrap(row)
        late = self.moved(row)
        with self.assertRaisesRegex(ValueError, "不影响"):
            self.wrap(late)
        self.engine.command(dict(op="cancel", jid=late["jid"]))
        self.engine.idle()
        self.assertEqual(late["phase"], "cancelled")
        self.assertEqual(self.runner.cancelled, {late["_children"][0]["jid"]})
        self.assertNotIn(late["jid"], self.runner.jobs)
        self.assertEqual((self.project / "fast.txt").read_text(), "fast\n")

    def test_nothing_to_summarize_yet(self):
        self.runner.blocked = {"agy", "codex"}
        row = self.send(members=["codex", "agy"])
        self.assertTrue(self.runner.waiting.wait(4))
        with self.assertRaisesRegex(ValueError, "还没有成员交付"):
            self.wrap(row)
        self.runner.blocked.clear()
        self.finish(row)

    def test_conflict_with_newer_project_keeps_both_versions(self):
        row = self.slow_round()
        self.runner.answers["agy"] = {"one.txt": b"slow version\n"}
        self.runner.edits[row["_children"][1]["jid"]] = {"one.txt": b"slow version\n"}
        self.wrap(row)
        late = self.moved(row)
        self.file.write_text("newer user version\n")
        self.release(late["_children"][0])
        self.engine.idle()
        self.assertEqual(late["phase"], "done", late["error"])
        [card] = [b for b in late["blocks"] if b["kind"] == "subagent"]
        self.assertEqual((card["state"], card["mergeState"]), ("ok", "conflict"))
        self.assertEqual(self.file.read_text(), "newer user version\n")

    def test_deleting_the_conversation_also_ends_the_moved_member(self):
        row = self.slow_round()
        self.wrap(row)
        late = self.moved(row)
        self.engine.command(dict(op="deleteSession", sid=self.sid))
        self.engine.idle()
        self.assertEqual(self.engine.turns, {})
        for turn in (row, late):
            self.assertFalse((self.engine.runs / turn["jid"]).exists())
        self.assertFalse((self.engine.runs / late["_children"][0]["jid"]).exists())


if __name__ == "__main__":
    unittest.main()
