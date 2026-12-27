"""Cross-device answers are pinned to the model's actual turn and replay safely."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from threading import Barrier
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, init, result, uid
from test_engine_agents import FakeLocal


def ask(text, choices=()):
    return "LINY_QUESTION " + json.dumps(
        dict(question=text, options=list(choices)), ensure_ascii=False
    )


class InboxFlowTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="Liny 问题 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.project = self.root / "示例"
        self.project.mkdir()
        (self.project / "source").write_text("base")
        self.store = self.root / "workspace"
        self.remote = FakeMini()
        self.local = FakeLocal()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.local)
        )
        self.start()

    def start(self):
        self.client = Probe(self.store, self.remote)
        self.addCleanup(self.client.stop)

    def task(self, response, **fields):
        request = (
            dict(
                op="send",
                jid=uid(),
                sid=uid(),
                project=str(self.project),
                provider="claude",
                model="",
                mode="ask",
                auto=False,
                prompt="整理明信片",
            )
            | fields
        )
        jid = request["jid"]
        runner = self.remote if request["provider"] == "claude" else self.local
        runner.frames[jid].append(
            ("ok", 1, [init(request["sid"]), result(request["sid"], response)])
        )
        self.client.command(request)
        return jid

    def wait(self, jid):
        self.client.event(jid, "done")
        return self.client.turns[jid]

    def reply(self, turn, index=0, *, request=None, expect_error=False, **fields):
        ticket = uid()
        message = (
            dict(
                op="answerQuestion",
                jid=turn["jid"],
                ticket=ticket,
                id=turn["questions"][index]["id"],
                requestID=request or uid(),
            )
            | fields
        )
        self.client.command(message)
        ack = next(e for e in self.client.history if e.get("ticket") == ticket)
        self.assertEqual(ack["kind"], "answerReceipt")
        self.assertEqual(bool(ack["message"]), expect_error, ack)
        return ack

    def prompt(self, jid):
        runner = self.remote if jid in self.remote.jobs else self.local
        return "\n".join(
            part["text"] for part in runner.jobs[jid]["message"]["message"]["content"]
        )

    def test_duplicate_questions_across_blocks_are_not_an_implementation(self):
        hidden = ask("这是内部内容")
        blocks = [
            dict(kind="text", body=ask("纸张？", ["哑光"])),
            dict(kind="text", body=hidden, hidden=True),
            dict(kind="text", body=ask("纸张？", ["哑光", "亮面"])),
        ]
        turn = dict(jid=uid(), blocks=blocks)
        engine.answer_queue.capture(turn)
        self.assertTrue(turn["questionOnly"])
        self.assertTrue(turn["_explicitQuestion"])
        self.assertEqual(len(turn["questions"]), 1)
        self.assertEqual(turn["questions"][0]["options"], ["哑光", "亮面"])
        self.assertEqual(blocks[1]["body"], hidden)

    def test_skipping_questions_refreshes_journal_without_another_turn(self):
        self.client.restore()
        turn = self.wait(self.task(ask("纸张？") + "\n" + ask("份数？")))
        self.client.idle()

        def summary():
            return next(
                e["journal"]["summary"]
                for e in reversed(self.client.history)
                if e["kind"] == "journal" and e["sid"] == turn["sid"]
            )

        self.assertIn("仍待用户回答：纸张？", summary())
        self.reply(turn, dismiss=True)
        self.assertNotIn("仍待用户回答：纸张？", summary())
        self.assertIn("仍待用户回答：份数？", summary())
        self.reply(turn, 1, dismiss=True)
        self.assertNotIn("仍待用户回答", summary())
        self.assertNotIn("responseJID", turn)

    def test_two_members_two_questions_one_reply_isolated_retry_and_restart(self):
        marker = ask("需要哪种纸张？", ["哑光", "亮面"])
        one = self.wait(self.task(marker + "\n" + ask("份数？")))
        two = self.wait(self.task(marker, provider="codex"))
        self.assertEqual(len(one["questions"]), 2)
        self.assertNotIn("LINY_QUESTION", one["blocks"][-1]["body"])
        self.assertNotEqual(one["questions"][0]["id"], two["questions"][0]["id"])
        self.reply(one, choice="3", expect_error=True)
        self.reply(one, choice="1")
        self.assertNotIn("responseJID", one)
        self.assertNotIn("answer", two["questions"][0])
        self.client.stop()
        self.start()
        self.client.restore()
        one = self.client.turns[one["jid"]]
        ticket = uid()
        self.reply(one, 1, answer="三份", request=ticket)
        self.reply(one, 1, answer="三份", request=ticket)
        self.reply(one, 1, answer="四份", request=ticket, expect_error=True)
        self.reply(one, 1, answer="重复提交", expect_error=True)
        self.client.idle()
        resumed = one["responseJID"]
        actual = self.client.turns[resumed]
        self.assertEqual(actual["sid"], one["sid"])
        self.assertEqual(actual["questionSource"], one["jid"])
        self.assertIn("用户答复\n亮面", self.prompt(resumed))
        self.assertIn("用户答复\n三份", self.prompt(resumed))
        self.assertEqual(self.remote.attempts.count(resumed), 1)
        self.assertEqual(len(self.local.attempts), 1)
        two = self.client.turns[two["jid"]]
        self.reply(two, dismiss=True)
        self.assertNotIn("responseJID", two)

    def test_codex_answer_reuses_the_questions_saved_speed(self):
        for fast in (True, False):
            source = self.wait(self.task(ask("要用哪种纸？"), provider="codex", codexFast=fast))
            self.reply(source, answer="哑光")
            self.client.idle()
            resumed = source["responseJID"]
            self.assertIs(self.local.jobs[resumed]["options"]["codexFast"], fast)

    def test_explicit_question_holds_downstream_until_answer(self):
        group = uid()
        source = self.wait(
            self.task(
                ask("要用哪种纸？"), groupID=group, teamFlow="relay", teamInputs=[]
            )
        )
        downstream = self.task(
            "完成",
            groupID=group,
            teamFlow="relay",
            teamInputs=[source["jid"]],
            provider="agy",
        )
        self.client.event(downstream, "waiting")
        self.assertNotIn(downstream, self.local.attempts)
        self.reply(source, answer="哑光")
        self.client.idle()
        resumed = source["responseJID"]
        self.assertEqual(self.client.turns[downstream]["teamInputs"], [resumed])
        self.assertIn("已完成", self.prompt(downstream))
        self.assertEqual(self.client.turns[resumed]["groupID"], group)
        self.assertIn("哑光", self.prompt(resumed))

    def test_clarification_receives_prior_unmerged_work_and_contest_reuses_snapshot(
        self,
    ):
        first = uid()
        self.remote.edits[first] = {"source": b"pending"}
        source = self.wait(
            self.task(
                ask("用红色还是蓝色？"),
                jid=first,
                mode="edit",
                groupID=uid(),
                teamFlow="competition",
                teamInputs=[],
                verificationCommand="grep pending source",
            )
        )
        self.assertEqual(source["merge"], "preview")
        self.reply(source, answer="红色")
        self.client.idle()
        resumed = self.client.turns[source["responseJID"]]
        self.assertEqual(resumed["teamSnapshot"], source["teamSnapshot"])
        self.assertEqual(
            self.remote.jobs[resumed["jid"]]["files"]["source"], b"pending"
        )
        self.assertEqual(resumed["verifications"][-1]["state"], "passed")
        self.assertEqual(resumed["merge"], "preview")
        self.assertEqual((self.project / "source").read_text(), "base")

    def test_published_candidate_stays_part_of_contest_after_reply(self):
        first = uid()
        self.remote.edits[first] = {"source": b"candidate"}
        source = self.wait(
            self.task(
                ask("接下来印几份？"),
                jid=first,
                mode="edit",
                groupID=uid(),
                teamFlow="competition",
                teamInputs=[],
                verificationCommand="grep candidate source",
            )
        )
        self.client.idle()
        self.client.command(dict(op="apply", jid=first))
        self.client.idle()
        self.assertEqual(source["merge"], "applied")
        self.reply(source, answer="三份")
        self.client.idle()
        resumed = self.client.turns[source["responseJID"]]
        self.assertEqual(
            self.remote.jobs[resumed["jid"]]["files"]["source"], b"candidate"
        )
        self.assertEqual(resumed["verifications"][0]["state"], "passed")
        self.assertEqual(resumed["teamSnapshot"], source["teamSnapshot"])

    def test_plain_question_must_not_be_counted_as_a_successful_relay(self):
        group = uid()
        source = self.wait(
            self.task(
                "请确认要用 A 还是 B？", groupID=group, teamFlow="relay", teamInputs=[]
            )
        )
        downstream = self.task(
            "后序",
            groupID=group,
            teamFlow="relay",
            teamInputs=[source["jid"]],
            provider="agy",
        )
        self.client.event(downstream, "waiting")
        self.assertTrue(source["questionOnly"])
        self.assertFalse(engine.team_brief.has_result(source))
        self.reply(source, dismiss=True)
        self.client.idle()
        self.assertEqual(self.client.turns[downstream]["phase"], "error")
        self.assertNotIn(downstream, self.local.attempts)

    def test_deleting_a_question_releases_waiting_team_and_rejects_stale_reply(self):
        group = uid()
        source = self.wait(
            self.task(ask("哪种纸？"), groupID=group, teamFlow="relay", teamInputs=[])
        )
        following = self.task(
            "后序",
            groupID=group,
            teamFlow="relay",
            teamInputs=[source["jid"]],
            provider="agy",
        )
        self.client.event(following, "waiting")
        self.client.command(dict(op="deleteSession", sid=source["sid"]))
        self.client.idle()
        self.assertNotIn(source["jid"], self.client.turns)
        self.assertEqual(self.client.turns[following]["phase"], "error")
        self.assertNotIn(following, self.local.attempts)
        self.reply(source, answer="不应继续", expect_error=True)

    def test_multi_reply_preserves_options_without_showing_wire_ids(self):
        source = self.wait(
            self.task(
                ask("纸张？", ["亮面", "哑光"])
                + "\n"
                + ask("印几份？", ["三份", "五份"])
            )
        )
        self.reply(source, choice="0")
        self.reply(source, 1, answer="第二个")
        self.client.idle()
        jid = source["responseJID"]
        self.assertIn("2. 五份", self.prompt(jid))
        self.assertNotIn(source["jid"], self.client.turns[jid]["prompt"])
        self.assertNotIn("原任务", self.client.turns[jid]["prompt"])

    def test_ack_checkpoint_survives_lost_queue_submission(self):
        turn = self.wait(self.task(ask("请提供标题")))
        ticket = uid()
        with patch.object(self.client, "enqueue", return_value=None):
            self.reply(turn, request=ticket, answer="草稿")
        self.assertNotIn(turn["responseJID"], self.client.turns)
        self.client.stop()
        self.start()
        self.client.restore()
        self.client.idle()
        recovered = self.client.turns[turn["jid"]]
        self.reply(recovered, request=ticket, answer="草稿")
        self.assertEqual(self.remote.attempts.count(turn["responseJID"]), 1)

    def test_restore_rechecks_disabled_team_provider_before_queueing_reply(self):
        source = self.wait(
            self.task(ask("纸张？"), groupID=uid(), teamFlow="relay", teamInputs=[])
        )
        ticket = uid()
        with patch.object(self.client, "enqueue", return_value=None):
            self.reply(source, request=ticket, answer="哑光")
        self.client.stop()
        self.start()
        self.client.enabled = frozenset(["codex"])
        self.client.restore()
        self.client.idle(allow_problem=True)
        recovered = self.client.turns[source["jid"]]
        self.assertNotIn(source["responseJID"], self.client.turns)
        self.assertNotIn("answer", recovered["questions"][0])
        self.client.enabled = frozenset(["claude"])
        self.reply(recovered, request=ticket, answer="哑光")
        self.client.idle(allow_problem=True)
        self.assertEqual(self.remote.attempts.count(recovered["responseJID"]), 1)

    def test_restore_does_not_reopen_an_already_queued_reply(self):
        source = self.wait(self.task(ask("纸张？")))
        ticket = uid()
        with patch.object(self.client, "enqueue", return_value=None):
            self.reply(source, request=ticket, answer="哑光")
        self.client.stop()
        self.start()
        enqueue = self.client.enqueue

        def fail_after_save(*args, **kwargs):
            enqueue(*args, **kwargs)
            raise OSError("模拟入队后的状态写入失败")

        with patch.object(self.client, "enqueue", fail_after_save):
            self.client.restore()
        self.client.idle(allow_problem=True)
        recovered = self.client.turns[source["jid"]]
        self.assertEqual(recovered["responseJID"], source["responseJID"])
        self.assertEqual(recovered["questions"][0]["answer"], "哑光")
        self.reply(recovered, request=ticket, answer="哑光")
        self.assertEqual(self.remote.attempts.count(source["responseJID"]), 1)

    def test_live_reply_publishes_answer_after_late_checkpoint_failure(self):
        source = self.wait(self.task(ask("纸张？")))
        ticket = uid()
        enqueue = self.client.enqueue

        def fail_after_save(*args, **kwargs):
            enqueue(*args, **kwargs)
            raise OSError("模拟入队后的状态写入失败")

        with patch.object(self.client, "enqueue", fail_after_save):
            self.reply(source, request=ticket, answer="哑光")
        self.client.idle(allow_problem=True)
        visible = next(
            event["turn"]
            for event in reversed(self.client.history)
            if event["kind"] == "turn" and event["turn"]["jid"] == source["jid"]
        )
        self.assertEqual(visible["questions"][0]["answer"], "哑光")
        self.assertEqual(visible["responseJID"], source["responseJID"])
        self.reply(source, request=ticket, answer="哑光")
        self.assertEqual(self.remote.attempts.count(source["responseJID"]), 1)

    def test_answer_bound_to_original_session_and_latest_memory(self):
        note = dict(
            id=uid(),
            title="拼版",
            revision=1,
            body="使用旧间距",
            sourceJID=uid(),
            history=["不应传输"],
        )
        source = self.wait(self.task(ask("需要哪种纸？"), memoryRefs=[note]))
        self.assertNotIn("history", source["memoryRefs"][0])
        self.assertIn("使用旧间距", self.prompt(source["jid"]))
        other = self.wait(self.task("普通回复", provider="codex", sid=source["sid"]))
        self.assertNotIn("使用旧间距", self.prompt(other["jid"]))
        self.assertNotIn("questions", other)
        self.reply(
            source,
            answer="指定照片纸",
            memoryRefs=[dict(note, body="改为新间距", revision=2)],
        )
        self.client.idle()
        new = self.client.turns[source["responseJID"]]
        self.assertEqual(new["provider"], "claude")
        self.assertEqual(new["memoryRefs"][0]["revision"], 2)
        self.assertIn("改为新间距", self.prompt(new["jid"]))
        self.assertNotIn("使用旧间距", self.prompt(new["jid"]))
        self.assertNotIn(note["sourceJID"], self.prompt(new["jid"]))
        self.assertIn("指定照片纸", self.prompt(new["jid"]))

    def test_image_belongs_to_the_original_message_not_its_answers(self):
        image = self.root / "sample.png"
        image.write_bytes(b"\x89PNG\r\n\x1a\n")
        photo = dict(kind="image", id=uid(), name=image.name, path=str(image))
        ref = dict(kind="reference", id=uid(), name="source", path=str(self.project / "source"))
        source = self.wait(self.task(ask("选哪张？"), attachments=[photo, ref]))
        self.client.idle()

        def image_count(jid):
            parts = self.remote.jobs[jid]["message"]["message"]["content"]
            return sum(part["type"] == "image" for part in parts)

        self.assertEqual(image_count(source["jid"]), 1)
        self.reply(source, answer="第一张")
        self.client.idle()
        child = source["responseJID"]
        self.assertEqual(self.client.turns[child]["attachments"], [ref])
        self.assertEqual(image_count(child), 0)
        self.assertIn("第一张", self.prompt(child))
        self.assertEqual(source["attachments"], [photo, ref])

        # An explicit resend in the same session can even reuse the original attachment ID.
        manual = self.wait(self.task("收到", sid=source["sid"], attachments=[photo]))
        self.client.idle()
        self.assertEqual(image_count(manual["jid"]), 1)

        # Simulate a pre-fix reply on disk. Loading history must leave the original intact.
        self.client.stop()
        saved = self.store / "Runs" / child / "turn.json"
        data = json.loads(saved.read_bytes())
        data["attachments"] = [photo, ref]
        saved.write_text(json.dumps(data))
        self.start()
        self.client.restore()
        self.client.idle()
        visible = {e["turn"]["jid"]: e["turn"]["attachments"]
                   for e in self.client.history if e["kind"] == "turn"}
        self.assertEqual(visible[source["jid"]], [photo, ref])
        self.assertEqual(visible[child], [ref])
        self.assertEqual(visible[manual["jid"]], [photo])
        self.assertEqual(json.loads(saved.read_bytes())["attachments"], [photo, ref])

    def test_reply_never_treats_a_concurrent_edit_as_the_original(self):
        first = uid()
        self.remote.edits[first] = {"source": b"candidate"}
        turn = self.wait(self.task(ask("印几份？"), jid=first, mode="edit"))
        self.client.idle()
        (self.project / "source").write_text("parallel-edit")
        (self.project / "unrelated").write_text("current")
        self.reply(turn, answer="三份")
        self.client.idle()
        jid = turn["responseJID"]
        resumed = self.client.turns[jid]
        self.assertEqual(
            self.remote.jobs[jid]["files"],
            {"source": b"candidate", "unrelated": b"current"},
        )
        diff = engine.changes.diff(self.client.stage(resumed), "source")
        self.assertIn("-base", diff)
        self.assertNotIn("parallel-edit", diff)
        self.client.command(dict(op="apply", jid=jid))
        self.client.idle()
        self.assertIn("source", resumed["conflicts"])
        self.assertEqual((self.project / "source").read_text(), "parallel-edit")

    def test_question_cannot_be_answered_by_a_different_queue_or_after_disable(self):
        a = self.wait(self.task(ask("请选择模板")))
        b = self.wait(self.task(ask("请选择模板")))
        self.reply(a, id=b["questions"][0]["id"], answer="一", expect_error=True)
        self.client.enabled = frozenset(["codex"])
        self.reply(a, answer="一", expect_error=True)
        self.assertNotIn("responseJID", a)
        self.assertNotIn("answer", a["questions"][0])
        self.client.enabled = frozenset(["claude"])
        self.reply(a, answer="一")
        self.client.idle()
        self.assertEqual(len(self.remote.attempts), 3)

    def test_malformed_memory_not_sent(self):
        for item in [
            None,
            {"id": uid()},
            {"id": "x", "title": "a", "revision": True, "body": "abc"},
        ]:
            with self.assertRaises(ValueError):
                self.task("invalid", memoryRefs=[item])
        self.assertEqual(self.remote.attempts, [])

    def test_codex_approval_exactly_once(self):
        jid = self.task("普通回复", provider="codex")
        t = self.wait(jid)
        t["phase"] = "run"
        t["_step"] = "poll"
        card = dict(
            id=uid(),
            title="选择",
            detail="示例",
            choices=[{"id": "once", "label": "本次"}],
        )
        t["codexApproval"] = card
        ticket = uid()
        msg = dict(
            op="answerQuestion",
            jid=jid,
            ticket=ticket,
            requestID=uid(),
            id=card["id"],
            choice="once",
        )
        with patch.object(self.local, "answer", create=True) as send:
            self.client.command(msg)
            self.client.command(msg)
            self.client.command(dict(msg, requestID=uid()))
            send.assert_called_once_with(jid, card["id"], "once")
        messages = [
            e["message"] for e in self.client.history if e.get("ticket") == ticket
        ]
        self.assertEqual(messages[:2], ["", ""])
        self.assertTrue(messages[-1])

    def test_mac_and_phone_race_one_continuation_and_retry_after_restart(self):
        marker = ask("封面用什么颜色？")
        source = self.wait(self.task(marker))
        qid = source["questions"][0]["id"]
        stamp = uid()
        # Mac requests use a bare ID. PhoneLink scopes the same ID to the device.
        requests = [
            dict(op="answerQuestion", jid=source["jid"], id=qid, ticket=uid(),
                 requestID=key, answer=text)
            for key, text in [(stamp, "雾蓝色"), (uid() + "/" + stamp, "栗红色")]
        ]
        gate = Barrier(2, timeout=8)

        def send(message):
            gate.wait()
            self.client.command(message)

        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(send, requests))
        self.client.idle()
        receipts = [e for e in self.client.history if e["kind"] == "answerReceipt"]
        self.assertCountEqual([e["ticket"] for e in receipts], [r["ticket"] for r in requests])
        successes = [e["ticket"] for e in receipts if not e["message"]]
        self.assertEqual(len(successes), 1)
        winner, loser = sorted(requests, key=lambda r: r["ticket"] != successes[0])
        continuation = source["responseJID"]
        self.assertEqual(source["questions"][0]["answer"], winner["answer"])
        self.assertEqual(self.remote.attempts, [source["jid"], continuation])
        self.assertIn(winner["answer"], self.prompt(continuation))
        self.assertNotIn(loser["answer"], self.prompt(continuation))

        self.client.stop()
        self.start()
        self.client.restore()
        self.client.idle()
        original = self.client.turns[source["jid"]]
        newer = self.wait(self.task(marker, sid=source["sid"]))
        self.assertNotEqual(newer["questions"][0]["id"], qid)
        self.reply(original, request=winner["requestID"], answer=winner["answer"])
        self.reply(original, request=loser["requestID"], answer=loser["answer"], expect_error=True)
        self.reply(newer, id=qid, request=winner["requestID"], answer=winner["answer"], expect_error=True)
        self.client.idle()
        self.assertEqual(original["responseJID"], continuation)
        self.assertNotIn("answer", newer["questions"][0])
        self.assertNotIn("responseJID", newer)
        self.assertEqual(self.remote.attempts, [source["jid"], continuation, newer["jid"]])

    def test_phone_approval_after_mac_cancel_while_stopping_and_after_completion(self):
        jid, sid = uid(), uid()
        card = dict(id=uid(), title="选择", detail="合成请求",
                    choices=[dict(id="once", label="本次")])
        self.local.frames[jid].append(
            ("running", 1, [init(sid), dict(type="codexApproval", card=card)])
        )
        self.local.hold_from[jid] = 1
        self.client.command(dict(op="send", jid=jid, sid=sid, project=str(self.project),
                                 provider="codex", mode="ask", prompt="排版"))
        self.client.event(jid, "run", lambda t: t.get("codexApproval") == card)
        late = dict(op="answerQuestion", jid=jid, requestID=uid() + "/" + uid(),
                    id=card["id"], choice="once")
        tickets = [uid(), uid()]
        with patch.object(self.local, "answer", create=True) as send:
            # Hold the lock so the first delivery lands after stop is recorded
            # but before the polling worker can retire the live approval card.
            with self.client.stateLock:
                self.client.command(dict(op="cancel", jid=jid))
                self.assertFalse(self.client.can_stop(self.client.turns[jid]))
                self.client.command(dict(late, ticket=tickets[0]))
            self.client.event(jid, "cancelled")
            self.client.command(dict(late, ticket=tickets[1]))
            self.client.idle()
            send.assert_not_called()
        receipts = [e for e in self.client.history if e["kind"] == "answerReceipt"]
        self.assertEqual([e["ticket"] for e in receipts], tickets)
        self.assertTrue(all(e["message"] for e in receipts))
        self.assertEqual(self.local.attempts, [jid])
        self.assertNotIn("responseJID", self.client.turns[jid])
        self.assertNotIn("codexApproval", self.client.turns[jid])
