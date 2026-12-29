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
from test_engine import FakeMini, LegacyProbe as Probe, engine, init, result, uid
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

    def test_revision_answer_keeps_the_private_tree_and_the_selected_retest(self):
        first, group, sid = uid(), uid(), uid()
        self.remote.edits[first] = {"source": b"candidate"}
        original = self.wait(self.task("初版", sid=sid, jid=first, mode="edit", groupID=group))
        self.client.command(dict(op="verify", jid=first, command="grep repaired source"))
        self.client.idle()
        failed = original["verifications"][-1]
        self.assertEqual(failed["state"], "failed")
        (self.project / "source").write_text("on disk")
        second = uid()
        self.remote.edits[second] = {"source": b"repaired"}
        revision = self.wait(self.task(ask("继续吗？"), sid=sid, jid=second, mode="edit",
                                       groupID=group, revisionOf=first, revisionCheck=failed["id"]))
        self.client.idle()
        self.assertEqual(self.remote.jobs[second]["files"]["source"], b"candidate")
        self.reply(revision, answer="继续")
        self.client.idle()
        resumed = self.client.turns[revision["responseJID"]]
        self.assertEqual(resumed["revisionOf"], second)
        self.assertEqual(self.remote.jobs[resumed["jid"]]["files"]["source"], b"repaired")
        self.assertEqual(resumed["verifications"][-1]["state"], "passed")
        self.assertEqual((self.project / "source").read_text(), "on disk")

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


class StructuredAnswerQueueTests(InboxFlowTests):
    def binding_for(self, turn, *, call_id=None, attempt_id="1", role="host", delivery="queue", **extra):
        data = {
            "project_id": str(self.project),
            "session_id": turn["sid"],
            "task_id": turn["jid"],
            "attempt_id": attempt_id,
            "call_id": call_id or uid(),
            "role": role,
            "delivery": delivery,
        }
        data.update(extra)
        return data

    def start_running_turn(self, *, provider="codex", prompt="整理交付"):
        jid, sid = uid(), uid()
        runner = self.remote if provider == "claude" else self.local
        runner.frames[jid].append(("running", 1, [init(sid)]))
        runner.hold_from[jid] = 1
        self.client.command(
            dict(
                op="send",
                jid=jid,
                sid=sid,
                project=str(self.project),
                provider=provider,
                mode="ask",
                prompt=prompt,
            )
        )
        self.client.event(jid, "run")
        turn = self.client.turns[jid]
        turn["orchestrationVersion"] = 1
        self.client.save(turn)
        return turn

    def finish_running_turn(self, turn, body="等待你的决定。"):
        runner = self.remote if turn["provider"] == "claude" else self.local
        runner.frames[turn["jid"]].append(("ok", 2, [result(turn["sid"], body)]))
        runner.hold_from.pop(turn["jid"], None)
        self.client.interrupt[turn["jid"]].set()
        self.client.event(turn["jid"], "done")
        return self.client.turns[turn["jid"]]

    def answer_by_id(self, turn, qid, *, request=None, expect_error=False, **fields):
        ticket = uid()
        message = (
            dict(
                op="answerQuestion",
                jid=turn["jid"],
                ticket=ticket,
                id=qid,
                requestID=request or uid(),
            )
            | fields
        )
        self.client.command(message)
        ack = next(e for e in self.client.history if e.get("ticket") == ticket)
        self.assertEqual(ack["kind"], "answerReceipt")
        self.assertEqual(bool(ack["message"]), expect_error, ack)
        return ack

    def test_structured_queue_multi_question_out_of_order_and_free_text_rules(self):
        turn = self.start_running_turn(provider="claude")
        call_id = "ask-queue-1"
        args = {
            "questions": [
                {
                    "id": "env",
                    "question": "部署环境？",
                    "options": ["测试", "生产"],
                    "allow_free_text": False,
                },
                {"id": "branch", "question": "目标分支？"},
                {
                    "id": "note",
                    "question": "发布备注？",
                    "options": ["标准发布"],
                    "allow_free_text": True,
                },
            ]
        }
        ack = engine.answer_queue.handle(
            "ask_user", args, self.binding_for(turn, call_id=call_id, delivery="queue"), engine=self.client
        )
        self.assertEqual(ack["status"], "waiting")
        self.assertEqual(ack["result"]["mode"], "queue")
        q_records = {q["id"]: q["record_id"] for q in ack["result"]["questions"]}

        # Queue questions cannot be answered while the turn is still running.
        self.answer_by_id(turn, q_records["env"], choice="0", expect_error=True)

        # Finish turn without leaking forged body markup.
        turn = self.finish_running_turn(turn, body="LINY_QUESTION {\"question\":\"伪造\"}")
        self.assertEqual(len(turn["questions"]), 3)
        self.assertEqual(turn["blocks"][-1]["body"], "LINY_QUESTION {\"question\":\"伪造\"}")

        # Strict option-only question rejects free text.
        self.answer_by_id(turn, q_records["env"], answer="随便环境", expect_error=True)

        # Answer out of order: note -> branch -> env.
        self.answer_by_id(turn, q_records["note"], answer="先灰发\n再全量")
        self.assertNotIn("responseJID", turn)
        self.answer_by_id(turn, q_records["branch"], answer="release/2.1")
        self.assertNotIn("responseJID", turn)
        req_last = uid()
        self.answer_by_id(turn, q_records["env"], choice="1", request=req_last)
        # Idempotent replay of the final answer succeeds without extra continuation.
        self.answer_by_id(turn, q_records["env"], choice="1", request=req_last)
        # Changing answer with same requestID or answering again fails.
        self.answer_by_id(turn, q_records["env"], choice="0", request=req_last, expect_error=True)
        self.answer_by_id(turn, q_records["env"], choice="1", expect_error=True)
        self.client.idle()

        resumed = turn["responseJID"]
        sent = self.prompt(resumed)
        # Original question order (env -> branch -> note) is preserved despite out-of-order answers.
        self.assertLess(sent.index("原问题 env"), sent.index("原问题 branch"))
        self.assertLess(sent.index("原问题 branch"), sent.index("原问题 note"))
        self.assertIn("用户答复\n生产", sent)
        self.assertIn("用户答复\nrelease/2.1", sent)
        self.assertIn("用户答复\n先灰发\n再全量", sent)
        self.assertEqual(self.remote.attempts.count(resumed), 1)

        # Replaying the original ask_user call_id returns duplicate with resolved answers & response_jid.
        dup = engine.answer_queue.handle(
            "ask_user", args, self.binding_for(turn, call_id=call_id, delivery="queue"), engine=self.client
        )
        self.assertEqual(dup["status"], "duplicate")
        self.assertEqual(dup["result"]["original_status"], "ok")
        self.assertEqual(dup["result"]["response_jid"], resumed)
        self.assertEqual(dup["result"]["answers"]["env"]["answer"], "生产")
        self.assertEqual(dup["result"]["answers"]["branch"]["answer"], "release/2.1")

    def test_live_multi_question_wait_and_single_callback_without_continuation(self):
        turn = self.start_running_turn(provider="codex")
        callbacks = []
        call_id = "ask-live-1"
        args = {
            "questions": [
                {"id": "paper", "question": "纸张？", "options": ["哑光", "亮面"], "allow_free_text": False},
                {"id": "copies", "question": "份数？"},
            ]
        }
        binding = self.binding_for(
            turn, call_id=call_id, delivery="live", native_request_id="rpc-42", turn_id="turn-9"
        )
        res = engine.answer_queue.handle(
            "ask_user", args, binding, engine=self.client, on_resolve=callbacks.append
        )
        self.assertEqual(res["status"], "waiting")
        self.assertEqual(res["result"]["mode"], "live")
        q_records = {q["id"]: q["record_id"] for q in res["result"]["questions"]}

        # Duplicate live call while waiting returns duplicate without extra cards.
        dup = engine.answer_queue.handle("ask_user", args, binding, engine=self.client)
        self.assertEqual(dup["status"], "duplicate")
        self.assertEqual(dup["result"]["original_status"], "waiting")
        self.assertEqual(len(turn["questions"]), 2)

        # Wait on another thread while answering on the main thread (engine locks remain free).
        with ThreadPoolExecutor(max_workers=1) as pool:
            waiter = pool.submit(engine.answer_queue.wait_live, self.client, turn["jid"], call_id, timeout=5.0)
            # Answer second question first; live call must not resolve yet.
            self.answer_by_id(turn, q_records["copies"], answer="五份")
            self.assertEqual(callbacks, [])
            # Reject free text on strict-choice question.
            self.answer_by_id(turn, q_records["paper"], answer="铜版纸", expect_error=True)
            req = uid()
            self.answer_by_id(turn, q_records["paper"], choice="0", request=req)
            # Duplicate reply receipt must not trigger a second callback.
            self.answer_by_id(turn, q_records["paper"], choice="0", request=req)
            settled = waiter.result(timeout=5.0)

        self.assertEqual(settled["status"], "ok")
        self.assertEqual(settled["call_id"], call_id)
        self.assertEqual(settled["result"]["native_request_id"], "rpc-42")
        self.assertEqual(settled["result"]["turn_id"], "turn-9")
        self.assertEqual(settled["result"]["answers"]["paper"]["answer"], "哑光")
        self.assertEqual(settled["result"]["answers"]["copies"]["answer"], "五份")
        self.assertEqual(len(callbacks), 1)
        self.assertEqual(callbacks[0]["status"], "ok")
        self.assertNotIn("responseJID", turn)
        self.assertEqual(self.local.attempts, [turn["jid"]])

        # Now add a queue question later in the same turn; continuation must only include queue answers.
        q_ack = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "confirm", "question": "要归档吗？", "options": ["是", "否"]}]},
            self.binding_for(turn, call_id="ask-queue-after-live", delivery="queue"),
            engine=self.client,
        )
        self.assertEqual(q_ack["status"], "waiting")
        confirm_id = q_ack["result"]["questions"][0]["record_id"]
        turn = self.finish_running_turn(turn, body="已完成初稿。")
        self.assertNotIn("questionOnly", turn)
        self.answer_by_id(turn, confirm_id, choice="0")
        self.client.idle()
        resumed = turn["responseJID"]
        sent = self.prompt(resumed)
        self.assertIn("原问题 confirm", sent)
        self.assertIn("用户答复\n是", sent)
        self.assertNotIn("原问题 paper", sent)
        self.assertNotIn("五份", sent)

    def test_live_mac_and_phone_race_resolves_exactly_once(self):
        turn = self.start_running_turn(provider="codex")
        callbacks = []
        call_id = "ask-live-race"
        res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "color", "question": "封面颜色？"}]},
            self.binding_for(turn, call_id=call_id, delivery="live"),
            engine=self.client,
            on_resolve=callbacks.append,
        )
        qid = res["result"]["questions"][0]["record_id"]
        stamp = uid()
        requests = [
            dict(op="answerQuestion", jid=turn["jid"], id=qid, ticket=uid(), requestID=stamp, answer="雾蓝色"),
            dict(op="answerQuestion", jid=turn["jid"], id=qid, ticket=uid(), requestID=uid() + "/" + stamp, answer="栗红色"),
        ]
        gate = Barrier(2, timeout=8)

        def send(msg):
            gate.wait()
            self.client.command(msg)

        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(send, requests))

        receipts = [e for e in self.client.history if e["kind"] == "answerReceipt"]
        self.assertCountEqual([e["ticket"] for e in receipts], [r["ticket"] for r in requests])
        successes = [e["ticket"] for e in receipts if not e["message"]]
        self.assertEqual(len(successes), 1)
        winner = next(r for r in requests if r["ticket"] == successes[0])
        self.assertEqual(len(callbacks), 1)
        self.assertEqual(callbacks[0]["result"]["answers"]["color"]["answer"], winner["answer"])
        self.assertNotIn("responseJID", turn)
        self.finish_running_turn(turn, body="已完成。")

    def test_live_cancel_and_stopping_reject_late_answers_and_wake_waiters(self):
        turn = self.start_running_turn(provider="codex")
        callbacks = []
        call_id = "ask-live-cancel"
        res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "mode", "question": "继续吗？", "options": ["是", "否"]}]},
            self.binding_for(turn, call_id=call_id, delivery="live"),
            engine=self.client,
            on_resolve=callbacks.append,
        )
        qid = res["result"]["questions"][0]["record_id"]

        with ThreadPoolExecutor(max_workers=1) as pool:
            waiter = pool.submit(engine.answer_queue.wait_live, self.client, turn["jid"], call_id, timeout=5.0)
            # While stopping (stop marker written before phase leaves run), both new ask_user and late answers fail.
            with self.client.stateLock:
                self.client.command(dict(op="cancel", jid=turn["jid"]))
                self.assertFalse(self.client.can_stop(turn))
                late_ask = engine.answer_queue.handle(
                    "ask_user",
                    {"questions": [{"id": "late", "question": "迟到提问？"}]},
                    self.binding_for(turn, call_id="ask-late", delivery="live"),
                    engine=self.client,
                )
                self.assertEqual(late_ask["status"], "cancelled")
                self.answer_by_id(turn, qid, choice="0", expect_error=True)
            cancelled = engine.answer_queue.cancel_live(self.client, turn, reason="用户取消了任务。")
            settled = waiter.result(timeout=5.0)

        self.assertEqual(len(cancelled), 1)
        self.assertEqual(cancelled[0]["status"], "cancelled")
        self.assertEqual(settled["status"], "cancelled")
        self.assertEqual(len(callbacks), 1)
        self.assertEqual(callbacks[0]["status"], "cancelled")
        self.assertEqual(engine.answer_queue.pending(turn), [])
        self.assertTrue(turn["questions"][0]["cancelled"])
        self.assertTrue(turn["questions"][0]["dismissed"])
        # Answering after cancel also fails and never creates a continuation.
        self.answer_by_id(turn, qid, choice="0", expect_error=True)
        self.local.hold_from.pop(turn["jid"], None)
        self.client.interrupt[turn["jid"]].set()
        self.client.event(turn["jid"], "cancelled")
        self.assertNotIn("responseJID", turn)

    def test_restart_retires_live_questions_and_preserves_queue_questions_and_dedup(self):
        # 1) Live turn with one completed call and one in-flight waiting call.
        live_turn = self.start_running_turn(provider="codex")
        done_call = "live-done-before-restart"
        done_res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "q_done", "question": "第一步？"}]},
            self.binding_for(live_turn, call_id=done_call, delivery="live"),
            engine=self.client,
        )
        self.answer_by_id(live_turn, done_res["result"]["questions"][0]["record_id"], answer="选甲")
        hang_call = "live-hang-at-restart"
        hang_res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "q_hang", "question": "第二步？"}]},
            self.binding_for(live_turn, call_id=hang_call, delivery="live"),
            engine=self.client,
        )
        hang_qid = hang_res["result"]["questions"][0]["record_id"]

        # 2) Queue turn with 2 questions, 1 answered before restart.
        q_turn = self.start_running_turn(provider="claude")
        q_call = "queue-across-restart"
        q_args = {
            "questions": [
                {"id": "first", "question": "第一题？", "options": ["A", "B"]},
                {"id": "second", "question": "第二题？"},
            ]
        }
        q_res = engine.answer_queue.handle(
            "ask_user", q_args, self.binding_for(q_turn, call_id=q_call, delivery="queue"), engine=self.client
        )
        q_map = {q["id"]: q["record_id"] for q in q_res["result"]["questions"]}
        q_turn = self.finish_running_turn(q_turn, body="")
        self.assertTrue(q_turn["questionOnly"])
        self.answer_by_id(q_turn, q_map["first"], choice="1")

        # Simulate process restart.
        self.client.stop()
        self.local.hold_from.pop(live_turn["jid"], None)
        self.start()
        self.client.restore()

        restored_live = self.client.turns[live_turn["jid"]]
        self.assertEqual(engine.answer_queue.pending(restored_live, delivery="live"), [])
        self.assertEqual(engine.answer_queue.get_call(restored_live, hang_call)["status"], "cancelled")
        self.assertEqual(engine.answer_queue.get_call(restored_live, done_call)["status"], "ok")
        # Late answer to retired live question after restart is rejected.
        self.answer_by_id(restored_live, hang_qid, answer="迟到", expect_error=True)
        # Replaying completed live call after restart returns duplicate with original ok answer.
        replay_done = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "q_done", "question": "第一步？"}]},
            self.binding_for(restored_live, call_id=done_call, delivery="live"),
            engine=self.client,
        )
        self.assertEqual(replay_done["status"], "duplicate")
        self.assertEqual(replay_done["result"]["original_status"], "ok")
        self.assertEqual(replay_done["result"]["answers"]["q_done"]["answer"], "选甲")

        restored_q = self.client.turns[q_turn["jid"]]
        # Replaying queue call after restart returns duplicate without adding cards.
        replay_q = engine.answer_queue.handle(
            "ask_user", q_args, self.binding_for(restored_q, call_id=q_call, delivery="queue"), engine=self.client
        )
        self.assertEqual(replay_q["status"], "duplicate")
        self.assertEqual(len(restored_q["questions"]), 2)
        # Answering the remaining question resumes exactly once with both answers.
        self.answer_by_id(restored_q, q_map["second"], answer="自由答案")
        self.client.idle()
        resumed = restored_q["responseJID"]
        sent = self.prompt(resumed)
        self.assertIn("用户答复\nB", sent)
        self.assertIn("用户答复\n自由答案", sent)
        self.assertEqual(self.remote.attempts.count(resumed), 1)

    def test_out_of_order_attempt_retirement_isolates_stale_calls_and_answers(self):
        turn = self.start_running_turn(provider="codex")
        old_callbacks = []
        old_res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "target", "question": "旧尝试问题？"}]},
            self.binding_for(turn, call_id="old-call", attempt_id="1", delivery="live"),
            engine=self.client,
            on_resolve=old_callbacks.append,
        )
        old_qid = old_res["result"]["questions"][0]["record_id"]

        # Switch to attempt 2 (e.g., retry or fallback).
        cancelled = engine.answer_queue.advance_attempt(self.client, turn, "2")
        self.assertEqual(len(cancelled), 1)
        self.assertEqual(old_callbacks[0]["status"], "cancelled")

        # Stale call from retired attempt 1 is rejected as cancelled.
        stale = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "late", "question": "迟到旧尝试？"}]},
            self.binding_for(turn, call_id="stale-call", attempt_id="1", delivery="live"),
            engine=self.client,
        )
        self.assertEqual(stale["status"], "cancelled")

        # Attempt 2 can ask the same business id with a fresh record_id and callback.
        new_callbacks = []
        new_res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "target", "question": "新尝试问题？"}]},
            self.binding_for(turn, call_id="new-call", attempt_id="2", delivery="live"),
            engine=self.client,
            on_resolve=new_callbacks.append,
        )
        self.assertEqual(new_res["status"], "waiting")
        new_qid = new_res["result"]["questions"][0]["record_id"]
        self.assertNotEqual(new_qid, old_qid)

        # Late answer for attempt 1 fails and never touches attempt 2.
        self.answer_by_id(turn, old_qid, answer="旧答案", expect_error=True)
        self.assertEqual(new_callbacks, [])

        # Answer for attempt 2 succeeds cleanly.
        self.answer_by_id(turn, new_qid, answer="新答案")
        self.assertEqual(len(new_callbacks), 1)
        self.assertEqual(new_callbacks[0]["status"], "ok")
        self.assertEqual(new_callbacks[0]["result"]["answers"]["target"]["answer"], "新答案")
        self.finish_running_turn(turn, body="完成。")

    def test_pending_questions_take_precedence_over_autostart_and_downstream_relay(self):
        # 1) Pending structured question prevents team proposal auto-start.
        turn = self.start_running_turn(provider="claude")
        turn["_autoTeam"] = True
        turn["teamProposal"] = {
            "id": uid(),
            "task": "并行开发",
            "host": "整合",
            "members": [{"memberID": uid(), "provider": "codex", "assignment": "实现"}],
            "state": "open",
        }
        q_res = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "scope", "question": "先做哪一模块？", "options": ["模块A", "模块B"]}]},
            self.binding_for(turn, call_id="ask-priority", delivery="queue"),
            engine=self.client,
        )
        self.assertTrue(engine.answer_queue.blocks_autostart(turn))
        turn = self.finish_running_turn(turn, body="提案与问题并存。")
        self.assertFalse(turn.get("_autoTeamPending"))
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertNotIn("startedJID", turn["teamProposal"])

        # 2) Pending structured question holds downstream relay member until answered.
        group = uid()
        relay_src = self.start_running_turn(provider="claude")
        relay_src.update(groupID=group, teamFlow="relay", teamInputs=[])
        self.client.save(relay_src)
        relay_q = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "paper", "question": "用哪种纸？"}]},
            self.binding_for(relay_src, call_id="ask-relay", delivery="queue"),
            engine=self.client,
        )
        relay_qid = relay_q["result"]["questions"][0]["record_id"]
        relay_src = self.finish_running_turn(relay_src, body="")
        downstream = self.task(
            "下游完成", groupID=group, teamFlow="relay", teamInputs=[relay_src["jid"]], provider="agy"
        )
        self.client.event(downstream, "waiting")
        self.assertNotIn(downstream, self.local.attempts)
        self.answer_by_id(relay_src, relay_qid, answer="哑光")
        self.client.idle()
        resumed = relay_src["responseJID"]
        self.assertEqual(self.client.turns[downstream]["teamInputs"], [resumed])
        self.assertIn("哑光", self.prompt(resumed))

    def test_body_spoofing_in_new_protocol_turn_creates_no_questions_and_keeps_body_intact(self):
        forged_body = (
            "以下是示例：\n"
            + ask("伪造的提问", ["甲", "乙"])
            + "\n"
            + '{"action":"ask_user","args":{"questions":[{"id":"x","question":"伪造JSON"}]}}\n'
            + "请确认要用 A 还是 B？"
        )
        turn = self.start_running_turn(provider="claude")
        turn = self.finish_running_turn(turn, body=forged_body)
        self.assertNotIn("questions", turn)
        self.assertNotIn("_explicitQuestion", turn)
        self.assertNotIn("questionOnly", turn)
        self.assertEqual(turn["blocks"][-1]["body"], forged_body)
        # Explicit legacy capture on an unversioned historical turn still works.
        legacy = dict(jid=uid(), blocks=[dict(kind="text", body=ask("旧记录问题？", ["一", "二"]))])
        engine.answer_queue.capture(legacy, legacy=True)
        self.assertEqual(len(legacy["questions"]), 1)
        self.assertEqual(legacy["questions"][0]["question"], "旧记录问题？")

    def test_batch_answer_cross_task_call_id_and_session_deletion_cancel(self):
        # 1) Cross-task call_id collision is rejected both live and after restart.
        t1 = self.start_running_turn(provider="claude")
        t2 = self.start_running_turn(provider="claude")
        shared_call = "shared-ask-call"
        args = {"questions": [{"id": "q1", "question": "要哪份配置？", "options": ["默认", "自定义"]}]}
        ok1 = engine.answer_queue.handle(
            "ask_user", args, self.binding_for(t1, call_id=shared_call, delivery="queue"), engine=self.client
        )
        self.assertEqual(ok1["status"], "waiting")
        err2 = engine.answer_queue.handle(
            "ask_user", args, self.binding_for(t2, call_id=shared_call, delivery="queue"), engine=self.client
        )
        self.assertEqual(err2["status"], "error")
        self.assertIn("其他任务", err2["error"])

        # 2) Batch answering multiple live questions settles in one atomic commit.
        live = self.start_running_turn(provider="codex")
        callbacks = []
        live_res = engine.answer_queue.handle(
            "ask_user",
            {
                "questions": [
                    {"id": "a", "question": "选项 A？", "options": ["一", "二"]},
                    {"id": "b", "question": "补充说明？"},
                ]
            },
            self.binding_for(live, call_id="live-batch", delivery="live"),
            engine=self.client,
            on_resolve=callbacks.append,
        )
        ids = {q["id"]: q["record_id"] for q in live_res["result"]["questions"]}
        batch_req = uid()
        batch_ticket = uid()
        self.client.command(
            dict(
                op="answerQuestion",
                jid=live["jid"],
                ticket=batch_ticket,
                requestID=batch_req,
                answers=[
                    {"id": ids["b"], "answer": "自由内容"},
                    {"id": ids["a"], "choice": "1"},
                ],
            )
        )
        ack = next(e for e in self.client.history if e.get("ticket") == batch_ticket)
        self.assertEqual(ack["message"], "")
        self.assertEqual(len(callbacks), 1)
        self.assertEqual(callbacks[0]["result"]["answers"]["a"]["answer"], "二")
        self.assertEqual(callbacks[0]["result"]["answers"]["b"]["answer"], "自由内容")
        self.assertEqual([item["id"] for item in callbacks[0]["result"]["items"]], ["a", "b"])

        # 3) cancel_turn and deleteSession reject further ask_user and answers.
        cancelled = engine.answer_queue.cancel_turn(self.client, t1, reason="会话中止。")
        self.assertEqual(len(cancelled), 1)
        self.assertEqual(cancelled[0]["status"], "cancelled")
        self.assertEqual(engine.answer_queue.pending(t1), [])
        self.finish_running_turn(t1, body="完成。")
        self.finish_running_turn(live, body="完成。")
        self.remote.hold_from.pop(t2["jid"], None)
        self.client.command(dict(op="deleteSession", sid=t2["sid"]))
        self.client.idle()
        after_del = engine.answer_queue.handle(
            "ask_user",
            {"questions": [{"id": "q", "question": "已删会话？"}]},
            self.binding_for(t2, call_id="after-delete", delivery="queue"),
            engine=self.client,
        )
        self.assertEqual(after_del["status"], "error")

        # 4) Cross-task call_id ownership survives restart.
        self.client.stop()
        self.start()
        self.client.restore()
        t3 = self.start_running_turn(provider="claude")
        cross_after_restart = engine.answer_queue.handle(
            "ask_user",
            args,
            self.binding_for(t3, call_id=shared_call, delivery="queue"),
            engine=self.client,
        )
        self.assertEqual(cross_after_restart["status"], "error")
        self.assertIn("其他任务", cross_after_restart["error"])
        self.finish_running_turn(t3, body="完成。")
