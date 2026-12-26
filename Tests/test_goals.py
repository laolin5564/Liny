"""Exercise the real durable goal queue, filesystem merge and command execution."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, init, result, uid
from test_engine_agents import FakeLocal


class GoalMini(FakeMini):
    """Script a bounded list of model responses, never a live model."""

    def __init__(self):
        super().__init__()
        self.script = []
        self.before = None

    def dispatch(self, jid, sid, base, message, options):
        if not self.script:
            raise RuntimeError("不应重复派工")
        if self.before:
            self.before(jid)
        edits, answer = self.script.pop(0)
        self.edits[jid] = edits
        self.frames[jid].append(("ok", 100, [init(sid), result(sid, answer)]))
        return super().dispatch(jid, sid, base, message, options)

    def text(self, jid):
        return "\n".join(part.get("text", "") for part in self.jobs[jid]["message"]["message"]["content"])


class GoalTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="Liny 自动接续 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.store = self.root / "记录"
        self.project = self.root / "合成项目"
        self.project.mkdir()
        self.source = self.project / "a"
        self.source.write_text("start\n")
        self.sid, self.jid = uid(), uid()
        self.remote = GoalMini()
        self.local = FakeLocal()
        self.enterContext(patch.object(engine.localrun, "LocalRunner", return_value=self.local))
        self.start()

    def start(self):
        self.c = Probe(self.store, self.remote)
        self.addCleanup(self.c.stop)
        self.c.restore()

    def request(self, **changes):
        return dict(
            op="send", sid=self.sid, jid=self.jid, project=str(self.project), prompt="完成双文件目标",
            mode="edit", auto=True, goalCommand="echo 'a: 未通过'; grep -qx final a",
        ) | changes

    def control(self, action, **kwargs):
        return dict(op="goalControl", action=action, jid=self.jid, requestID=uid()) | kwargs

    def test_failure_feeds_real_log_and_preserves_cumulative_result(self):
        self.remote.script = [
            ({"a": b"first\n", "b": b"keep\n"}, "第一步"),
            ({"a": b"final\n"}, "第二步"),
        ]
        snapshots = []
        self.remote.before = lambda _: snapshots.append(self.source.read_text())
        self.c.command(self.request(goalCommand="echo 'a: expect final'; touch residue; grep -qx final a && grep -qx keep b"))
        self.c.idle()
        self.assertEqual(len(self.c.turns), 2)
        first, last = self.c.turns.values()
        self.assertEqual([first["goal"]["state"], last["goal"]["state"]], ["retrying", "passed"])
        self.assertEqual(first["goal"]["nextJID"], last["jid"])
        self.assertEqual(last["goal"]["previousJID"], first["jid"])
        self.assertEqual(last["goal"]["round"], 2)
        self.assertEqual(first["verifications"][0]["exitCode"], 1)
        self.assertEqual(last["verifications"][0]["exitCode"], 0)
        self.assertIn("> a: expect final", self.remote.text(last["jid"]))
        self.assertIn("完成双文件目标", self.remote.text(last["jid"]))
        self.assertEqual(self.remote.jobs[last["jid"]]["files"], {"a": b"first\n", "b": b"keep\n"})
        self.assertEqual(snapshots, ["start\n", "start\n"])
        self.assertEqual(self.source.read_text(), "final\n")
        self.assertFalse((self.project / "residue").exists())
        self.assertEqual((self.project / "b").read_text(), "keep\n")
        self.c.command(dict(op="undo", jid=last["jid"]))
        self.c.idle()
        self.assertEqual(self.source.read_text(), "start\n")
        self.assertFalse((self.project / "b").exists())
        self.c.stop()
        self.start()
        self.c.idle()
        self.assertEqual(len(self.remote.attempts), 2)
        journal = [e["journal"] for e in self.c.history if e["kind"] == "journal"][-1]
        self.assertIn("实际验收通过", journal["summary"])
        self.assertEqual(journal["sources"], [self.jid, last["jid"]])

    def test_pause_resume_idempotent_manual_merge_after_restart(self):
        self.remote.script = [
            ({"b": b"held\n"}, "保留内容"), ({"a": b"final\n"}, "完成其余部分"),
        ]
        self.remote.hold_from[self.jid] = 0
        self.c.command(self.request(auto=False))
        self.c.event(self.jid, "run")
        pause = self.control("pause")
        self.c.command(pause)
        self.c.command(pause)
        del self.remote.hold_from[self.jid]
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "paused")
        self.c.stop()
        self.start()
        resume = self.control("resume", text="保留 b")
        self.c.command(resume)
        self.c.command(resume)
        self.c.idle()
        first, last = self.c.turns.values()
        self.assertEqual(first["goal"]["nextJID"], last["jid"])
        self.assertEqual(last["goal"]["state"], "passed")
        self.assertEqual(last["merge"], "preview")
        self.assertIn("保留 b", self.remote.text(last["jid"]))
        self.assertEqual(self.source.read_text(), "start\n")
        self.assertFalse((self.project / "b").exists())
        self.c.command(dict(op="apply", jid=last["jid"]))
        self.c.idle()
        self.assertEqual(self.source.read_text(), "final\n")
        self.assertEqual((self.project / "b").read_text(), "held\n")
        self.assertEqual(len(self.remote.attempts), 2)

    def test_clarification_carries_unpublished_files_and_frozen_references(self):
        sid, jid = uid(), uid()
        self.remote.script = [
            ({}, "来源标记：折页"),
            ({"b": b"held\n"}, 'LINY_QUESTION {"question":"标题用什么？"}'),
            ({"a": b"final\n"}, "已完成"),
        ]
        self.c.command(dict(op="send", sid=sid, jid=jid, project=str(self.project), mode="ask", prompt="来源"))
        self.c.idle()
        self.c.command(self.request(sessionRefs=[
            dict(kind="reply", sid=sid, jid=jid, title="来源", excerpt="伪造正文"),
        ]))
        self.c.idle()
        first = self.c.turns[self.jid]
        self.assertEqual(first["goal"]["state"], "waiting")
        self.assertNotIn("verifications", first)
        self.assertIn("折页", first["sessionRefs"][0]["excerpt"])
        self.assertNotIn("伪造正文", self.remote.text(self.jid))
        self.c.command(dict(op="deleteSession", sid=sid))
        self.c.idle()
        answer = dict(op="answerQuestion", jid=self.jid, id=first["questions"][0]["id"],
                      ticket=uid(), requestID=uid(), answer="浅绿封面")
        self.c.command(answer)
        self.c.command(answer)
        self.c.idle()
        last = self.c.turns[first["responseJID"]]
        self.assertEqual(last["goal"]["id"], self.jid)
        self.assertEqual(last["goal"]["state"], "passed")
        self.assertIn("折页", self.remote.text(last["jid"]))
        self.assertIn("浅绿封面", self.remote.text(last["jid"]))
        self.assertEqual((self.project / "b").read_text(), "held\n")
        self.assertEqual(len(self.remote.attempts), 3)

    def test_clean_project_check_and_cancel_verification(self):
        self.remote.script = [({}, "检查已有文件"), ({}, "清洁副本")]
        self.c.command(self.request(goalCommand="grep -qx start a"))
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "passed")
        other = uid()
        self.c.command(self.request(jid=other, goalCommand="sleep 60"))
        self.c.event(other, "verify")
        self.c.command(dict(op="cancel", jid=other))
        self.c.idle()
        self.assertEqual(self.c.turns[other]["goal"]["state"], "cancelled")
        self.assertEqual(self.c.turns[other]["verifications"][-1]["state"], "cancelled")
        self.assertEqual(len(self.remote.attempts), 2)

    def test_interrupted_check_does_not_replay_or_claim_success(self):
        self.remote.script = [({"a": b"unverified\n"}, "完成")]
        self.c.command(self.request(goalCommand="exit 127"))
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "blocked")
        self.c.stop()
        file = self.store / "Runs" / self.jid / "turn.json"
        data = json.loads(file.read_text())
        data.update(phase="verify", _step="verify", ended=0)
        data["goal"].update(state="checking", canResume=False)
        data["verifications"][0].update(state="running", exitCode=None)
        file.write_text(json.dumps(data))
        self.start()
        self.c.idle()
        t = self.c.turns[self.jid]
        self.assertEqual(t["goal"]["state"], "blocked")
        self.assertTrue(t["goal"]["canResume"])
        self.assertEqual([c["state"] for c in t["verifications"]], ["interrupted"])
        self.assertEqual(self.remote.attempts, [self.jid])
        self.assertEqual(self.source.read_text(), "start\n")

    def test_crash_between_saving_next_id_and_delivery(self):
        self.remote.script = [({"a": b"first\n"}, "工作中"), ({"a": b"final\n"}, "验收完成")]
        with patch.object(engine.goals, "_deliver", return_value=None):
            self.c.command(self.request())
            self.c.idle()
        saved = self.c.turns[self.jid]["goal"]["nextJID"]
        self.assertNotIn(saved, self.c.turns)
        self.c.stop()
        self.start()
        self.c.idle()
        self.assertEqual(self.remote.attempts, [self.jid, saved])
        self.assertEqual(self.c.turns[saved]["goal"]["state"], "passed")
        self.assertEqual(self.source.read_text(), "final\n")

    def test_invalid_combinations_cannot_silently_create_a_plain_turn(self):
        for extra in [dict(mode="ask"), dict(goalCommand="  "), dict(steerTo=uid()), dict(groupID=uid())]:
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                self.c.command(self.request(**extra))
        self.assertFalse(self.c.turns)

    def test_nonfinal_visible_cross_provider_and_hidden_block(self):
        sid = self.sid
        interrupted = [
            init(sid),
            {"type": "assistant", "message": {"id": "text", "content": [
                {"type": "text", "text": "已写了步骤甲"},
                {"type": "thinking", "thinking": "排除这句话"},
            ]}},
        ]
        self.remote.script = [({}, "不该取到")]
        self.remote.frames[self.jid].append(("cancelled", 85, interrupted))
        self.c.command(dict(op="send", sid=sid, jid=self.jid, project=str(self.project), mode="ask", prompt="甲"))
        self.c.idle()
        next_id = uid()
        self.c.command(dict(op="send", sid=sid, jid=next_id, project=str(self.project), provider="codex",
                            mode="ask", prompt="接续"))
        self.c.idle()
        message = json.dumps(self.local.jobs[next_id]["message"], ensure_ascii=False)
        self.assertIn("已写了步骤甲", message)
        self.assertIn("非最终结果", message)
        self.assertNotIn("排除这句话", message)
        self.assertIn("capabilities", next(e for e in self.c.history if e["kind"] == "ready"))


if __name__ == "__main__":
    unittest.main()
