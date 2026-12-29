"""Exercise the real durable goal queue, filesystem merge and command execution."""

from __future__ import annotations

import base64
import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, LegacyProbe as Probe, block_call, engine, init, result, uid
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

    def test_answer_still_runs_when_updating_the_old_goal_card_fails(self):
        self.remote.script = [
            ({}, 'LINY_QUESTION {"question":"标题用什么？"}'),
            ({"a": b"final\n"}, "已完成"),
        ]
        self.c.command(self.request())
        self.c.idle()
        first = self.c.turns[self.jid]
        answer = dict(op="answerQuestion", jid=self.jid, id=first["questions"][0]["id"],
                      ticket=uid(), requestID=uid(), answer="春天")
        save = self.c.save

        def fail_old_card(turn, announce=True):
            if turn is first and announce and first["goal"]["state"] == "retrying":
                raise OSError("模拟进度保存失败")
            save(turn, announce)

        with patch.object(self.c, "save", side_effect=fail_old_card):
            self.c.command(answer)
        self.c.command(answer)
        self.c.idle(allow_problem=True)
        child = self.c.turns[first["responseJID"]]
        self.assertEqual(child["goal"]["state"], "passed")
        self.assertEqual(self.remote.attempts.count(child["jid"]), 1)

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

    def test_failed_pause_save_can_retry_the_same_request(self):
        self.remote.script = [({}, "等待验收")]
        with patch.object(self.c, "kick"):
            self.c.command(self.request())
        pause = self.control("pause")
        with patch.object(self.c, "save", side_effect=OSError("存储暂不可用")):
            with self.assertRaisesRegex(OSError, "存储暂不可用"):
                self.c.command(pause)
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "active")
        self.c.command(pause)
        self.c.stop()
        self.start()
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "paused")
        self.assertEqual(list(self.c.turns), [self.jid])

    def test_blocked_enqueue_is_not_retried_after_crash_before_complete(self):
        self.remote.script = [({}, "等待验收")]
        with patch.object(engine.goals, "_deliver", side_effect=ValueError("无法入队")), patch.object(self.c, "complete"):
            self.c.command(self.request())
            self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["phase"], "verify")
        self.c.stop()
        self.start()
        self.c.idle()
        first = self.c.turns[self.jid]
        self.assertEqual(first["phase"], "done")
        self.assertEqual(first["goal"]["state"], "blocked")
        self.assertIn("无法入队", first["goal"]["detail"])
        self.assertEqual(list(self.c.turns), [self.jid])

    def test_failed_resume_reports_error_and_same_request_can_retry(self):
        self.remote.script = [({}, "等待补充"), ({"a": b"final\n"}, "已修复")]
        self.c.command(self.request(goalCommand="grep -qx final a || exit 127"))
        self.c.idle()
        resume = self.control("resume", text="沿用原方案", ticket=uid())
        with patch.object(self.c, "enqueue", side_effect=ValueError("项目暂不可用")):
            self.c.command(resume)
        receipt = next(e for e in self.c.history if e.get("ticket") == resume["ticket"])
        self.assertIn("项目暂不可用", receipt["message"])
        first = self.c.turns[self.jid]["goal"]
        self.assertTrue(first["canResume"])
        self.assertNotIn("nextJID", first)
        self.c.stop()
        self.start()
        self.c.command(resume)
        self.c.command(resume)
        self.c.idle()
        self.assertEqual(len(self.c.turns), 2)
        next_id = self.c.turns[self.jid]["goal"]["nextJID"]
        self.assertEqual(self.remote.attempts, [self.jid, next_id])
        self.assertEqual(self.c.turns[next_id]["goal"]["round"], 2)
        self.assertIn("沿用原方案", self.remote.text(next_id))

    def test_resume_receipt_survives_crash_before_dispatch(self):
        self.remote.script = [({}, "等待补充"), ({"a": b"final\n"}, "已修复")]
        self.c.command(self.request(goalCommand="grep -qx final a || exit 127"))
        self.c.idle()
        resume = self.control("resume", text="按原方案继续")
        with patch.object(engine.goals, "_deliver", side_effect=SystemExit()), self.assertRaises(SystemExit):
            self.c.command(resume)
        saved = self.c.turns[self.jid]["goal"]["nextJID"]
        self.c.stop()
        self.start()
        self.c.command(resume)
        self.c.idle()
        self.assertEqual(self.remote.attempts, [self.jid, saved])
        with self.assertRaisesRegex(ValueError, "不能更改内容"):
            self.c.command(dict(resume, text="其他方案"))

    def test_old_manual_pass_with_an_unrelated_later_check_does_not_send_again(self):
        command = "test -f ready || exit 127"
        self.remote.script = [({"a": b"proposal\n"}, "候选")]
        self.c.command(self.request(goalCommand=command))
        self.c.idle()
        task = self.c.turns[self.jid]
        self.assertEqual(task["goal"]["state"], "blocked")
        (self.project / "ready").write_text("ok\n")
        for script in (command, "grep -qx proposal a"):
            self.c.command(dict(op="verify", jid=self.jid, command=script))
            self.c.idle()
            self.assertEqual(task["verifications"][-1]["exitCode"], 0)
        checks = task["verifications"]
        self.assertEqual(checks[-1]["source"], checks[-2]["source"])
        self.assertEqual(task["goal"]["state"], "passed")
        self.assertEqual(self.remote.attempts, [self.jid])
        self.assertEqual(self.source.read_bytes(), b"start\n")
        self.c.stop()
        # The old engine did not refresh a blocked card on manual verification.
        # The user clicked Continue and the app quit after saving its outbox.
        path = self.c.stage(task) / "turn.json"
        data = json.loads(path.read_text())
        data.pop("_goalCheckID", None)
        data["goal"].update(state="retrying", nextJID=uid(), canResume=False)
        data["_goalNextPrompt"] = "继续这一目标，从保留的成果接着处理。"
        data["_goalReceipts"] = {uid(): ["resume", ""]}
        path.write_text(json.dumps(data))
        self.start()
        self.c.idle()
        restored = self.c.turns[self.jid]
        self.assertEqual(restored["goal"]["state"], "passed")
        self.assertNotIn("nextJID", restored["goal"])
        self.assertEqual(restored["verifications"], checks)
        self.assertEqual(list(self.c.turns), [self.jid])
        self.assertEqual(self.remote.attempts, [self.jid])
        self.assertEqual(self.source.read_bytes(), b"start\n")

    def test_restored_failure_without_exit_code_does_not_dispatch(self):
        self.remote.script = [({}, "检查项目")]
        self.c.command(self.request(goalCommand="exit 127"))
        self.c.idle()
        self.c.stop()
        file = self.store / "Runs" / self.jid / "turn.json"
        data = json.loads(file.read_text())
        data.update(phase="verify", _step="verify", ended=0)
        data["goal"].update(state="checking", canResume=False)
        data["verifications"][0].update(state="failed", exitCode=None)
        file.write_text(json.dumps(data))
        self.start()
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "blocked")
        self.assertEqual(self.remote.attempts, [self.jid])

    def test_cancelled_round_does_not_redeliver_stale_outbox(self):
        self.remote.script = [({}, "检查项目")]
        with patch.object(engine.goals, "_deliver", return_value=None):
            self.c.command(self.request())
            self.c.idle()
        first = self.c.turns[self.jid]
        saved = first["goal"]["nextJID"]
        self.c.finish_cancel(first)
        self.c.stop()
        self.start()
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "cancelled")
        self.assertNotIn(saved, self.c.turns)
        self.assertEqual(self.remote.attempts, [self.jid])

    def test_codex_goal_followup_keeps_the_original_speed(self):
        for fast in (True, False):
            turn = engine.new_turn(self.request(provider="codex", codexFast=fast), self.store)
            msg = engine.goals.followup(turn, uid(), "继续修复", turns={turn["jid"]: turn})
            self.assertIs(engine.new_turn(msg, self.store)["codexFast"], fast)

    def test_goal_verification_does_not_upload_the_original_photo_again(self):
        self.remote.script = [({}, "再检查"), ({"a": b"final\n"}, "已修复")]
        photo = self.root / "goal.png"
        photo.write_bytes(b"\x89PNG\r\n\x1a\n")
        item = dict(kind="image", id=uid(), name=photo.name, path=str(photo))
        self.c.command(self.request(attachments=[item]))
        self.c.idle()
        first, last = self.c.turns.values()
        self.assertEqual(first["attachments"], [item])
        self.assertEqual(last["attachments"], [])
        self.assertEqual(last["goal"]["state"], "passed")
        parts = self.remote.jobs[last["jid"]]["message"]["message"]["content"]
        self.assertFalse(any(part["type"] == "image" for part in parts))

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

    def test_mixed_attachments_on_answer_goal_retry_and_manual_resend(self):
        def item(kind, path):
            return dict(kind=kind, id=uid(), name=path.name, path=str(path))

        # Distinct payloads catch substitutions or duplicates even when image counts match.
        first = self.root / "甲.png"
        second = self.root / "乙.jpg"
        note = self.root / "说明.txt"
        images = [("image/png", b"\x89PNG\r\n\x1a\nfirst"), ("image/jpeg", b"\xff\xd8\xffsecond")]
        first.write_bytes(images[0][1])
        second.write_bytes(images[1][1])
        note.write_text("仅本次附上的正文")
        png, jpg = item("image", first), item("image", second)
        file, ref = item("file", note), item("reference", self.source)
        original = [png, ref, jpg, file]
        self.remote.script = [
            ({}, 'LINY_QUESTION {"question":"按哪张修改？"}'),
            ({}, "还需修复"),
            ({"a": b"final\n"}, "已修复"),
            ({}, "收到重发的附件"),
        ]
        self.c.command(self.request(attachments=original.copy()))
        self.c.idle()
        source = self.c.turns[self.jid]
        self.assertEqual(source["goal"]["state"], "waiting")
        answer = dict(op="answerQuestion", jid=self.jid, id=source["questions"][0]["id"],
                      ticket=uid(), requestID=uid(), answer="按第二张")
        self.c.command(answer)
        self.c.command(answer)
        self.c.idle()
        reply = self.c.turns[source["responseJID"]]
        retry = self.c.turns[reply["goal"]["nextJID"]]
        self.assertEqual(retry["goal"]["state"], "passed")

        # Explicitly reusing one photo under the same attachment ID must send it again.
        manual = self.request(jid=uid(), mode="ask", prompt="只看第二张", attachments=[ref, jpg])
        del manual["goalCommand"]
        self.c.command(manual)
        self.c.command(manual)
        self.c.idle()
        self.assertEqual(self.remote.attempts, [self.jid, reply["jid"], retry["jid"], manual["jid"]])
        for jid, attachments, expected_images in [
            (self.jid, original, images),
            (reply["jid"], [ref, file], []),
            (retry["jid"], [ref, file], []),
            (manual["jid"], [ref, jpg], images[1:]),
        ]:
            with self.subTest(jid=jid):
                self.assertEqual(self.c.turns[jid]["attachments"], attachments)
                parts = self.remote.jobs[jid]["message"]["message"]["content"]
                uploads = [part["source"] for part in parts if part["type"] == "image"]
                self.assertEqual(
                    [(p["media_type"], base64.b64decode(p["data"], validate=True)) for p in uploads],
                    expected_images,
                )
                body = "\n".join(part["text"] for part in parts if part["type"] == "text")
                self.assertEqual(body.count("项目中的文件或文件夹：a"), 1)
                self.assertEqual(body.count("仅本次附上的正文"), int(file in attachments))

    def assert_goal_files(self, state, merge, files, *, written=(), jid=None):
        self.c.idle()
        turn = self.c.turns[jid or self.jid]
        saved = json.loads((self.c.stage(turn) / "turn.json").read_text())
        for field in ("phase", "goal", "verifications", "merge", "written", "conflicts"):
            self.assertEqual(saved[field], turn[field], field)
        self.assertEqual(turn["phase"], "done", turn["error"])
        self.assertEqual(turn["goal"]["state"], state, turn["goal"]["detail"])
        self.assertEqual(turn["merge"], merge, turn["mergeError"])
        self.assertEqual(turn["written"], list(written))
        self.assertEqual({
            str(p.relative_to(self.project)): p.read_bytes()
            for p in self.project.rglob("*") if p.is_file()
        }, files)
        return turn

    def test_missing_executable_blocks_without_publishing_or_retrying(self):
        self.remote.script = [({"a": b"draft\n"}, "完成")]
        self.c.command(self.request(goalCommand="touch residue; ./liny-missing-check"))
        turn = self.assert_goal_files("blocked", "preview", {"a": b"start\n"})
        [check] = turn["verifications"]
        self.assertEqual((check["state"], check["exitCode"]), ("failed", 127))
        self.assertIn("liny-missing-check", check["output"])
        self.c.stop()
        self.start()
        restored = self.assert_goal_files("blocked", "preview", {"a": b"start\n"})
        self.assertEqual(restored["verifications"], [check])
        self.assertTrue(restored["goal"]["canResume"])
        self.assertNotIn("nextJID", restored["goal"])
        self.assertEqual(list(self.c.turns), [self.jid])
        self.assertEqual(self.remote.attempts, [self.jid])

    def test_pause_during_failed_check_survives_restart_before_goal_decision(self):
        self.remote.script = [({"b": b"held\n"}, "初稿"), ({"a": b"final\n"}, "修复")]
        command = "grep -qx final a && grep -qx held b || exit 23"
        # Persist the command result but interrupt the worker before it acts on it.
        with patch.object(engine.goals, "finish", return_value=None):
            with block_call(engine.competition.acceptance, "run") as checking:
                self.c.command(self.request(goalCommand=command))
                self.assertTrue(checking.wait(8))
                self.c.command(self.control("pause"))
            self.c.idle()
        first = self.c.turns[self.jid]
        self.assertEqual((first["phase"], first["goal"]["state"]), ("verify", "pausing"))
        [failure] = first["verifications"]
        self.assertEqual((failure["state"], failure["exitCode"]), ("failed", 23))
        self.c.stop()
        acceptance = engine.competition.acceptance
        with patch.object(acceptance, "run", wraps=acceptance.run) as run:
            self.start()
            paused = self.assert_goal_files("paused", "preview", {"a": b"start\n"})
            self.assertEqual(paused["verifications"], [failure])
            self.assertTrue(paused["goal"]["canResume"])
            self.assertNotIn("nextJID", paused["goal"])
            self.assertEqual(self.remote.attempts, [self.jid])
            run.assert_not_called()
            resume = self.control("resume")
            self.c.command(resume)
            self.c.command(resume)
            child = paused["goal"]["nextJID"]
            final = self.assert_goal_files("passed", "applied", {"a": b"final\n", "b": b"held\n"},
                                           written=("a", "b"), jid=child)
            self.assertEqual(final["goal"]["previousJID"], self.jid)
            self.assertEqual(list(self.c.turns), [self.jid, child])
            self.assertEqual(self.remote.attempts, [self.jid, child])
            run.assert_called_once()

    def test_passed_goal_manual_partial_apply_retry_and_undo_never_repeat_check(self):
        self.remote.script = [({"a": b"final\n", "b": b"new\n"}, "完成")]
        acceptance = engine.competition.acceptance
        run = self.enterContext(patch.object(acceptance, "run", wraps=acceptance.run))
        # Crash after the pass decision was saved, before the normal completion event.
        with patch.object(self.c, "complete"):
            self.c.command(self.request(auto=False, goalCommand="touch residue; grep -qx final a && grep -qx new b"))
            self.c.idle()
        [success] = self.c.turns[self.jid]["verifications"]
        self.assertEqual((success["state"], success["exitCode"]), ("passed", 0))
        self.c.stop()
        self.start()
        ready = self.assert_goal_files("passed", "preview", {"a": b"start\n"})
        self.assertFalse(ready["goal"]["canResume"])
        self.source.write_bytes(b"local\n")
        self.c.command(dict(op="apply", jid=self.jid))
        partial = self.assert_goal_files("passed", "partial", {"a": b"local\n", "b": b"new\n"}, written=("b",))
        self.assertEqual(partial["conflicts"], ["a"])
        self.c.stop()
        self.start()
        self.assert_goal_files("passed", "partial", {"a": b"local\n", "b": b"new\n"}, written=("b",))
        self.source.write_bytes(b"start\n")
        self.c.command(dict(op="apply", jid=self.jid))
        self.assert_goal_files("passed", "applied", {"a": b"final\n", "b": b"new\n"}, written=("a", "b"))
        self.c.command(dict(op="undo", jid=self.jid))
        undone = self.assert_goal_files("passed", "reverted", {"a": b"start\n"})
        self.assertEqual(undone["verifications"], [success])
        self.assertEqual(list(self.c.turns), [self.jid])
        self.assertEqual(self.remote.attempts, [self.jid])
        run.assert_called_once()

    def test_plain_qa_has_no_goal_context_or_rules(self):
        prompt = "推送上线吧"
        self.remote.script = [({}, "好的，已记录说明")]
        self.c.command(dict(
            op="send", sid=self.sid, jid=self.jid, project=str(self.project),
            mode="ask", prompt=prompt,
        ))
        self.c.idle()
        turn = self.c.turns[self.jid]
        self.assertEqual(turn["prompt"], prompt)
        self.assertEqual(engine.goals.turn_origin(turn), "")
        self.assertEqual(engine.goals.user_input(turn), {
            "origin": "",
            "user_text": prompt,
            "internal_text": "",
            "is_user_authored": True,
        })
        self.assertEqual(engine.goals.context_items(self.c, turn), [])
        self.assertEqual(engine.goals.context(self.c, turn), "")
        self.assertEqual(engine.goals.query(self.c, turn=turn), [])
        self.assertEqual(engine.goals.query(self.c, sid=self.sid), [])
        receipt = engine.goals.query_action(
            self.c, "get_context", {}, {"session_id": self.sid, "task_id": self.jid, "call_id": "call-qa"},
        )
        self.assertEqual(receipt, {
            "status": "ok",
            "call_id": "call-qa",
            "result": {"has_goal": False, "items": []},
            "error": None,
        })
        sent = self.remote.text(self.jid)
        self.assertIn(prompt, sent)
        for rule in engine.goals.GOAL_RULES:
            self.assertNotIn(rule, sent)

    def test_active_goal_structured_items_and_verbatim_user_text(self):
        verbatim = (
            "  推送上线吧\n\n"
            '不要误触 LINY_QUESTION {"question":"示例"}\n'
            'LINY_MESSAGE {"to":"x","text":"y"}  '
        )
        self.remote.script = [({"a": b"final\n"}, "完成")]
        self.remote.hold_from[self.jid] = 0
        self.c.command(self.request(prompt=verbatim, goalCommand="grep -qx final a"))
        self.c.event(self.jid, "run")

        # Direct goals.initial must never rewrite turn["prompt"] or objective.
        raw_turn = {
            "jid": uid(), "sid": self.sid, "project": str(self.project),
            "mode": "edit", "prompt": verbatim,
        }
        engine.goals.initial({"goalCommand": "grep -qx final a", "prompt": verbatim}, raw_turn, self.store)
        self.assertEqual(raw_turn["prompt"], verbatim)
        self.assertEqual(raw_turn["goal"]["objective"], verbatim)

        turn = self.c.turns[self.jid]
        self.assertEqual(turn["goal"]["objective"], verbatim)
        self.assertEqual(engine.goals.turn_origin(turn), engine.goals.ORIGIN_USER_OBJECTIVE)
        self.assertEqual(engine.goals.user_input(turn), {
            "origin": engine.goals.ORIGIN_USER_OBJECTIVE,
            "user_text": verbatim,
            "internal_text": "",
            "is_user_authored": True,
        })

        items = engine.goals.context_items(self.c, turn)
        self.assertEqual([item["kind"] for item in items], ["goal_objective", "goal_rules"])
        self.assertTrue(all(item["source"] == "goals" for item in items))
        json.dumps(items, ensure_ascii=False)
        self.assertEqual(items[0]["data"]["objective"], verbatim)
        self.assertEqual(items[0]["data"]["origin"], engine.goals.ORIGIN_USER_OBJECTIVE)
        self.assertEqual(items[0]["data"]["state"], "active")
        self.assertFalse(items[0]["data"]["delegated"])
        self.assertEqual(items[1]["data"]["rules"], list(engine.goals.GOAL_RULES))

        # Mutating returned copies must not alter stored goal state.
        items[0]["data"]["objective"] = "tampered"
        items[1]["data"]["rules"].clear()
        again = engine.goals.context_items(self.c, turn)
        self.assertEqual(again[0]["data"]["objective"], verbatim)
        self.assertEqual(again[1]["data"]["rules"], list(engine.goals.GOAL_RULES))

        # A delegated member turn resolves to parent goal as internal_advance.
        child = {"jid": uid(), "sid": self.sid, "project": str(self.project), "_parent": self.jid, "prompt": "子任务分工"}
        self.assertEqual(engine.goals.turn_origin(child, self.c.turns), engine.goals.ORIGIN_INTERNAL_ADVANCE)
        child_input = engine.goals.user_input(child, self.c.turns)
        self.assertEqual(child_input["origin"], engine.goals.ORIGIN_INTERNAL_ADVANCE)
        self.assertEqual(child_input["user_text"], "")
        self.assertFalse(child_input["is_user_authored"])
        child_items = engine.goals.context_items(self.c, child)
        self.assertEqual([item["kind"] for item in child_items], ["goal_objective", "goal_rules", "goal_continuation"])
        self.assertTrue(child_items[0]["data"]["delegated"])
        self.assertEqual(child_items[0]["data"]["objective"], verbatim)
        self.assertEqual(child_items[2]["data"]["origin"], engine.goals.ORIGIN_INTERNAL_ADVANCE)
        self.assertEqual(child_items[2]["data"]["reason"], "delegated_member")
        self.assertEqual(child_items[2]["data"]["parent_origin"], engine.goals.ORIGIN_USER_OBJECTIVE)
        self.assertFalse(child_items[2]["data"]["is_user_input"])

        del self.remote.hold_from[self.jid]
        self.c.idle()
        self.assertEqual(self.c.turns[self.jid]["goal"]["state"], "passed")
        # Completed goal no longer auto-loads full goal rules.
        self.assertEqual(engine.goals.context_items(self.c, self.c.turns[self.jid]), [])
        self.assertEqual(engine.goals.context(self.c, self.c.turns[self.jid]), "")

    def test_auto_retry_distinguishes_internal_continuation_and_completed_followup_qa(self):
        captured = {}
        original_items = engine.goals.context_items

        def spy_items(eng, turn, *args, **kwargs):
            result_items = original_items(eng, turn, *args, **kwargs)
            if turn.get("goal") and turn["goal"]["round"] == 2 and not kwargs.get("explicit"):
                captured["round2"] = result_items
                captured["round2_input"] = engine.goals.user_input(turn, eng.turns)
            return result_items

        self.remote.script = [
            ({"a": b"first\n"}, "第一步"),
            ({"a": b"final\n"}, "第二步"),
            ({}, "普通追问答复"),
        ]
        with patch.object(engine.goals, "context_items", side_effect=spy_items):
            self.c.command(self.request(goalCommand="echo 'a: expect final'; grep -qx final a"))
            self.c.idle()

        first, second = self.c.turns.values()
        self.assertEqual(engine.goals.turn_origin(first), engine.goals.ORIGIN_USER_OBJECTIVE)
        self.assertEqual(engine.goals.turn_origin(second), engine.goals.ORIGIN_AUTO_RETRY)
        self.assertEqual(captured["round2_input"]["origin"], engine.goals.ORIGIN_AUTO_RETRY)
        self.assertEqual(captured["round2_input"]["user_text"], "")
        self.assertFalse(captured["round2_input"]["is_user_authored"])
        self.assertTrue(captured["round2_input"]["internal_text"])

        r2_items = captured["round2"]
        self.assertEqual(
            [item["kind"] for item in r2_items],
            ["goal_objective", "goal_rules", "goal_continuation", "goal_verification"],
        )
        self.assertEqual(r2_items[2]["data"]["origin"], engine.goals.ORIGIN_AUTO_RETRY)
        self.assertEqual(r2_items[2]["data"]["reason"], "verification_failed")
        self.assertFalse(r2_items[2]["data"]["is_user_input"])
        self.assertEqual(r2_items[3]["data"]["scope"], "previous_round")
        self.assertEqual(r2_items[3]["data"]["exit_code"], 1)
        self.assertTrue(r2_items[3]["data"]["diagnostic_only"])
        self.assertIn("a: expect final", r2_items[3]["data"]["output"])

        # Explicit query of completed goal returns summary + history without full rules by default.
        explicit = engine.goals.query(self.c, sid=self.sid, include_history=True)
        self.assertEqual(
            [item["kind"] for item in explicit],
            ["goal_objective", "goal_continuation", "goal_verification", "goal_history"],
        )
        self.assertEqual(explicit[0]["data"]["state"], "passed")
        self.assertEqual(explicit[2]["data"]["scope"], "current_round")
        self.assertEqual(explicit[2]["data"]["exit_code"], 0)
        self.assertEqual([r["origin"] for r in explicit[3]["data"]["rounds"]], ["user_objective", "auto_retry"])

        # Plain follow-up Q&A in the same session does not load goal rules.
        qa_jid = uid()
        self.c.command(dict(
            op="send", sid=self.sid, jid=qa_jid, project=str(self.project),
            mode="ask", prompt="总结刚才改了什么",
        ))
        self.c.idle()
        qa_turn = self.c.turns[qa_jid]
        self.assertEqual(engine.goals.context_items(self.c, qa_turn), [])
        for rule in engine.goals.GOAL_RULES:
            self.assertNotIn(rule, self.remote.text(qa_jid))

    def test_pause_resume_without_and_with_verbatim_feedback_and_duplicate_advance(self):
        # Part A: pause -> resume without extra text => internal_advance, idempotent against duplicate advance.
        self.remote.script = [
            ({"b": b"held\n"}, "第一轮"),
            ({"a": b"final\n"}, "第二轮"),
        ]
        self.remote.hold_from[self.jid] = 0
        self.c.command(self.request(auto=False))
        self.c.event(self.jid, "run")
        pause = self.control("pause")
        self.c.command(pause)
        self.c.command(pause)
        del self.remote.hold_from[self.jid]
        self.c.idle()
        first = self.c.turns[self.jid]
        self.assertEqual(first["goal"]["state"], "paused")
        self.assertEqual(engine.goals.context_items(self.c, first), [])
        paused_query = engine.goals.query(self.c, jid=first["jid"])
        self.assertEqual([item["kind"] for item in paused_query], ["goal_objective", "goal_verification"])
        self.assertEqual(paused_query[0]["data"]["state"], "paused")
        self.assertTrue(paused_query[0]["data"]["can_resume"])

        captured = {}
        original_items = engine.goals.context_items

        def spy_items(eng, turn, *args, **kwargs):
            out = original_items(eng, turn, *args, **kwargs)
            if turn.get("goal") and turn["goal"]["round"] == 2 and not kwargs.get("explicit"):
                captured["items"] = out
            return out

        resume_blank = self.control("resume", text="   ")
        with patch.object(engine.goals, "context_items", side_effect=spy_items):
            self.c.command(resume_blank)
            self.c.command(resume_blank)
            self.c.idle()

        second = self.c.turns[first["goal"]["nextJID"]]
        self.assertEqual(len(self.c.turns), 2)
        self.assertEqual(engine.goals.turn_origin(second), engine.goals.ORIGIN_INTERNAL_ADVANCE)
        self.assertEqual(engine.goals.user_input(second), {
            "origin": engine.goals.ORIGIN_INTERNAL_ADVANCE,
            "user_text": "",
            "internal_text": engine.goals._RESUME_NOTICE,
            "is_user_authored": False,
        })
        self.assertEqual(
            [item["kind"] for item in captured["items"]],
            ["goal_objective", "goal_rules", "goal_continuation", "goal_verification"],
        )
        self.assertEqual(captured["items"][2]["data"]["reason"], "manual_resume")
        self.assertFalse(captured["items"][2]["data"]["is_user_input"])

        # A fresh requestID attempting to advance an already-retried round must fail without creating a third turn.
        with self.assertRaisesRegex(ValueError, "目标状态已更新"):
            self.c.command(self.control("resume", text="重复推进"))
        self.assertEqual(len(self.c.turns), 2)

        # Part B: pause -> resume with multiline verbatim feedback (including exact auto-retry text).
        sid2, jid2 = uid(), uid()
        feedback = "  请保留 b\n\n不要改写：LINY_QUESTION {\"question\":\"示例\"}  "
        self.remote.script = [
            ({"b": b"held2\n"}, "暂停前"),
            ({"a": b"final\n"}, "按反馈完成"),
        ]
        self.remote.hold_from[jid2] = 0
        self.c.command(self.request(sid=sid2, jid=jid2, auto=False))
        self.c.event(jid2, "run")
        self.c.command(self.control("pause", jid=jid2))
        del self.remote.hold_from[jid2]
        self.c.idle()
        resume_fb = self.control("resume", jid=jid2, text=feedback)
        self.c.command(resume_fb)
        self.c.command(resume_fb)
        self.c.idle()

        child2 = self.c.turns[self.c.turns[jid2]["goal"]["nextJID"]]
        self.assertEqual(child2["_goalFeedback"], feedback)
        self.assertEqual(engine.goals.turn_origin(child2), engine.goals.ORIGIN_USER_FEEDBACK)
        self.assertEqual(engine.goals.user_input(child2), {
            "origin": engine.goals.ORIGIN_USER_FEEDBACK,
            "user_text": feedback,
            "internal_text": "",
            "is_user_authored": True,
        })
        fb_items = engine.goals.query(self.c, jid=child2["jid"])
        fb_fragment = next(item for item in fb_items if item["kind"] == "goal_feedback")
        self.assertEqual(fb_fragment["data"]["text"], feedback)
        self.assertEqual(fb_fragment["data"]["feedback_kind"], "resume")
        self.assertTrue(fb_fragment["data"]["is_user_input"])

        # Restart preserves verbatim feedback and origin.
        self.c.stop()
        self.start()
        self.c.idle()
        reloaded = self.c.turns[child2["jid"]]
        self.assertEqual(reloaded["_goalFeedback"], feedback)
        self.assertEqual(engine.goals.turn_origin(reloaded), engine.goals.ORIGIN_USER_FEEDBACK)
        self.assertEqual(engine.goals.user_input(reloaded)["user_text"], feedback)

    def test_restart_preserves_feedback_outbox_and_legacy_origin_fallback(self):
        # User explicitly types the exact legacy auto-retry sentence as resume feedback;
        # crash before delivery, then restart: origin must remain user_feedback.
        literal_feedback = engine.goals._AUTO_RETRY_NOTICE
        self.remote.script = [
            ({}, "阻塞"),
            ({"a": b"final\n"}, "已恢复"),
        ]
        self.c.command(self.request(goalCommand="grep -qx final a || exit 127"))
        self.c.idle()
        resume = self.control("resume", text=literal_feedback)
        with patch.object(engine.goals, "_deliver", return_value=None):
            self.c.command(resume)
        saved_next = self.c.turns[self.jid]["goal"]["nextJID"]
        self.assertNotIn(saved_next, self.c.turns)

        self.c.stop()
        self.start()
        self.c.idle()
        restored_next = self.c.turns[saved_next]
        self.assertEqual(restored_next["goal"]["state"], "passed")
        self.assertEqual(engine.goals.turn_origin(restored_next), engine.goals.ORIGIN_USER_FEEDBACK)
        self.assertEqual(engine.goals.user_input(restored_next)["user_text"], literal_feedback)
        self.assertTrue(engine.goals.user_input(restored_next)["is_user_authored"])
        self.assertEqual(self.remote.attempts, [self.jid, saved_next])

        # Legacy records without _goalOrigin still infer origins safely.
        legacy_r1 = {"jid": "1" * 32, "prompt": "旧目标", "goal": {"id": "1" * 32, "round": 1}}
        legacy_retry = {
            "jid": "2" * 32,
            "prompt": engine.goals._AUTO_RETRY_NOTICE,
            "goal": {"id": "1" * 32, "round": 2, "previousJID": "1" * 32},
        }
        legacy_resume = {
            "jid": "3" * 32,
            "prompt": engine.goals._RESUME_NOTICE,
            "goal": {"id": "1" * 32, "round": 3, "previousJID": "2" * 32},
        }
        legacy_answer = {
            "jid": "4" * 32,
            "prompt": "问题\n回答",
            "questionSource": "3" * 32,
            "goal": {"id": "1" * 32, "round": 4, "previousJID": "3" * 32},
        }
        self.assertEqual(engine.goals.turn_origin(legacy_r1), engine.goals.ORIGIN_USER_OBJECTIVE)
        self.assertEqual(engine.goals.turn_origin(legacy_retry), engine.goals.ORIGIN_AUTO_RETRY)
        self.assertEqual(engine.goals.user_input(legacy_retry)["user_text"], "")
        self.assertEqual(engine.goals.turn_origin(legacy_resume), engine.goals.ORIGIN_INTERNAL_ADVANCE)
        self.assertEqual(engine.goals.user_input(legacy_resume)["user_text"], "")
        self.assertEqual(engine.goals.turn_origin(legacy_answer), engine.goals.ORIGIN_USER_FEEDBACK)
        self.assertEqual(engine.goals.user_input(legacy_answer)["user_text"], "问题\n回答")

    def test_query_action_binding_isolation_and_validation(self):
        self.remote.script = [({"a": b"final\n"}, "完成")]
        self.c.command(self.request(goalCommand="grep -qx final a"))
        self.c.idle()
        other_sid = uid()

        # Same session query via task_status returns goal summary + history, no full rules by default.
        ok = engine.goals.query_action(
            self.c, "task_status", {}, {"session_id": self.sid, "task_id": self.jid, "call_id": "c-ok"},
        )
        self.assertEqual(ok["status"], "ok")
        self.assertEqual(ok["call_id"], "c-ok")
        self.assertTrue(ok["result"]["has_goal"])
        self.assertEqual(ok["result"]["state"], "passed")
        self.assertEqual(
            [item["kind"] for item in ok["result"]["items"]],
            ["goal_objective", "goal_verification", "goal_history"],
        )

        # Explicit include_rules=True adds goal_rules on demand.
        with_rules = engine.goals.query_action(
            self.c,
            "get_context",
            {"include_rules": True},
            {"session_id": self.sid, "task_id": self.jid, "call_id": "c-rules"},
        )
        self.assertEqual(with_rules["status"], "ok")
        self.assertIn("goal_rules", [item["kind"] for item in with_rules["result"]["items"]])

        # Unrelated session sees no goal and cannot read across sessions by jid or goal_id.
        empty = engine.goals.query_action(
            self.c, "task_status", {}, {"session_id": other_sid, "call_id": "c-empty"},
        )
        self.assertEqual(empty["status"], "ok")
        self.assertFalse(empty["result"]["has_goal"])
        self.assertEqual(empty["result"]["items"], [])

        for bad_args in ({"jid": self.jid}, {"goal_id": self.jid}):
            denied = engine.goals.query_action(
                self.c, "get_context", bad_args, {"session_id": other_sid, "call_id": "c-deny"},
            )
            self.assertEqual(denied["status"], "error")
            self.assertEqual(denied["error"]["code"], "forbidden")

        # Validation errors on bad action / args / binding.
        self.assertEqual(
            engine.goals.query_action(self.c, "submit_plan", {}, {"session_id": self.sid, "call_id": "c1"})["error"]["code"],
            "unsupported_action",
        )
        self.assertEqual(
            engine.goals.query_action(self.c, "get_context", "bad", {"session_id": self.sid, "call_id": "c2"})["error"]["code"],
            "invalid_args",
        )
        self.assertEqual(
            engine.goals.query_action(self.c, "get_context", {"include_rules": "yes"}, {"session_id": self.sid, "call_id": "c3"})["error"]["code"],
            "invalid_args",
        )
        self.assertEqual(
            engine.goals.query_action(self.c, "get_context", {}, {"call_id": "c4"})["error"]["code"],
            "invalid_binding",
        )

        # Deleted session is no longer readable.
        self.c.command(dict(op="deleteSession", sid=self.sid))
        self.c.idle()
        after_delete = engine.goals.query_action(
            self.c, "task_status", {}, {"session_id": self.sid, "call_id": "c-del"},
        )
        self.assertEqual(after_delete["status"], "ok")
        self.assertFalse(after_delete["result"]["has_goal"])
        self.assertEqual(after_delete["result"]["items"], [])


if __name__ == "__main__":
    unittest.main()
