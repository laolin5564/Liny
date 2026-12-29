"""Offline integration tests for team dependencies in the durable Engine queues."""

from __future__ import annotations

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, LegacyProbe as Probe, engine, init, result, uid
from test_engine_agents import FakeLocal


class TeamFlowTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(prefix="Liny 团队编排 ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.project = self.root / "项目"
        self.project.mkdir()
        (self.project / "one.txt").write_text("original\n")
        self.store = self.root / "记录"
        self.group = uid()
        self.mini = FakeMini()
        self.local = FakeLocal()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.local)
        )
        self.start()

    def start(self):
        self.client = Probe(self.store, self.mini)
        self.addCleanup(self.client.stop)

    def member(self, provider, *inputs, flow="synthesis", **fields):
        message = dict(
            op="send",
            project=str(self.project),
            jid=uid(),
            sid=uid(),
            groupID=self.group,
            botID=uid(),
            botName="成员_" + provider,
            provider=provider,
            mode="ask",
            prompt="比较两条路线",
            assignment="分工_" + provider,
            instruction="私有角色_" + provider + "\n你本次负责的部分\n分工_" + provider,
        )
        if flow:
            message.update(teamFlow=flow, teamInputs=list(inputs))
        return message | fields

    def send(self, message, *, answer=None, fail=False, hold=False):
        runner = self.mini if message["provider"] == "claude" else self.local
        jid, sid = message["jid"], message["sid"]
        if hold:
            runner.hold_from[jid] = 0
        if fail:
            frame = dict(type="result", is_error=True, result="模拟上游失败")
            runner.frames[jid].append(("interrupted", 200, [init(sid), frame]))
        elif answer is not None:
            runner.frames[jid].append(("ok", 200, [init(sid), result(sid, answer)]))
        self.client.command(message)
        return jid

    def text(self, jid):
        runner = self.mini if jid in self.mini.jobs else self.local
        parts = runner.jobs[jid]["message"]["message"]["content"]
        return "\n".join(part["text"] for part in parts if part["type"] == "text")

    def waiting(self, jid):
        self.client.event(
            jid, "waiting", lambda t: t["canStop"] and not t["canPromote"]
        )
        self.assertNotIn(jid, self.local.attempts + self.mini.attempts)
        self.assertFalse((self.store / "Runs" / jid / "base").exists())

    def phase(self, jid):
        return self.client.turns[jid]["phase"]

    def test_legacy_group_is_parallel_without_handoff(self):
        first = self.send(self.member("claude", flow=None), hold=True)
        self.client.event(first, "run")
        second = self.send(self.member("codex", flow=None))
        self.client.event(second, "done")
        self.assertEqual(self.phase(first), "run")
        self.assertNotIn("分工_claude", self.text(second))
        del self.mini.hold_from[first]
        self.client.idle()
        self.client.stop()
        self.start()
        self.client.restore()
        self.client.idle()
        self.assertEqual(self.phase(first), "done")
        self.assertEqual(self.phase(second), "done")
        self.assertEqual(self.mini.attempts, [first])
        self.assertEqual(self.local.attempts, [second])

    def test_relay_captures_after_merge_and_passes_all_preceding_results(self):
        author = self.member("codex", flow="relay", mode="edit", auto=True)
        self.local.edits[author["jid"]]["one.txt"] = b"applied\n"
        first = self.send(author, answer="甲的交付", hold=True)
        self.client.event(first, "run")
        second = self.send(
            self.member("claude", first, flow="relay"), answer="乙的复核", hold=True
        )
        third = self.send(self.member("grok", first, second, flow="relay"))
        self.waiting(second)
        self.waiting(third)
        del self.local.hold_from[first]
        self.client.event(second, "run")
        self.assertEqual(self.client.turns[first]["merge"], "applied")
        self.assertEqual(self.mini.jobs[second]["files"]["one.txt"], b"applied\n")
        self.assertIn("甲的交付", self.text(second))
        self.assertNotIn(third, self.local.attempts)
        del self.mini.hold_from[second]
        self.client.idle()
        self.assertEqual(self.phase(third), "done")
        text = self.text(third)
        self.assertLess(text.index("甲的交付"), text.index("乙的复核"))
        self.assertNotIn("私有角色_codex", text)
        self.assertNotIn("私有角色_claude", text)
        self.assertEqual(self.local.attempts, [first, third])
        self.assertEqual(self.mini.attempts, [second])

    def test_synthesis_restores_wait_and_preserves_input_order_on_duplicate_send(self):
        first_msg = self.member("claude")
        first = self.send(first_msg, answer="先发后到的证据", hold=True)
        self.client.event(first, "run")
        second = self.send(self.member("agy"), answer="后发先到的证据")
        self.client.event(second, "done")
        path = self.root / "附件.txt"
        path.write_text("额外约束")
        attachment = dict(id=uid(), kind="file", path=str(path), name=path.name)
        request = self.member("codex", first, second, attachments=[attachment])
        final = self.send(request)
        self.waiting(final)
        self.client.command(request)
        self.client.stop()
        record = json.loads((self.store / "Runs" / final / "turn.json").read_bytes())
        self.assertEqual(record["teamInputs"], [first, second])
        self.assertEqual(record["teamFlow"], "synthesis")
        self.start()
        self.client.restore()
        self.waiting(final)
        self.client.command(first_msg)
        self.client.command(request)
        del self.mini.hold_from[first]
        self.client.idle()
        self.client.command(request)
        self.client.idle()
        self.assertEqual(self.phase(final), "done")
        row = self.client.turns[final]
        self.assertEqual(row["prompt"], request["prompt"])
        self.assertEqual(row["attachments"], [attachment])
        text = self.text(final)
        for value in (
            "先发后到的证据",
            "后发先到的证据",
            "额外约束",
            request["assignment"],
        ):
            self.assertEqual(text.count(value), 1)
        self.assertLess(text.index("先发后到的证据"), text.index("后发先到的证据"))
        self.assertTrue(text.endswith(request["prompt"]))
        self.assertEqual(self.mini.attempts, [first])
        self.assertEqual(self.local.attempts, [second, final])

    def test_synthesis_keeps_partial_results_but_waits_for_failure_to_settle(self):
        good = self.send(self.member("codex"), answer="可核验的结论")
        bad = self.send(self.member("grok"), hold=True, fail=True)
        self.client.event(good, "done")
        self.client.event(bad, "run")
        final = self.send(self.member("claude", good, bad))
        self.waiting(final)
        del self.local.hold_from[bad]
        self.client.idle()
        self.assertEqual(self.phase(bad), "error")
        self.assertEqual(self.phase(final), "done")
        self.assertEqual(self.client.turns[final]["teamMissing"], [bad])
        self.assertIn("可核验的结论", self.text(final))
        self.assertIn("成员_grok", self.text(final))
        self.assertEqual(self.mini.attempts, [final])
        self.assertCountEqual(self.local.attempts, [good, bad])

    def test_synthesis_without_any_usable_result_never_calls_the_model(self):
        failed = self.send(self.member("codex"), fail=True)
        empty = self.send(self.member("agy"), answer="")
        final = self.send(self.member("claude", failed, empty))
        self.client.idle()
        self.assertEqual(self.phase(failed), "error")
        self.assertEqual(self.phase(empty), "done")
        self.assertIn(self.phase(final), {"error", "cancelled"})
        self.assertFalse(self.mini.attempts)

    def test_relay_cannot_bypass_an_empty_immediate_predecessor(self):
        first = self.send(self.member("grok", flow="relay"), answer="早期结论")
        second = self.send(self.member("agy", first, flow="relay"), answer="")
        third = self.send(self.member("claude", first, second, flow="relay"))
        self.client.idle()
        self.assertEqual(self.phase(second), "done")
        self.assertIn(self.phase(third), {"error", "cancelled"})
        self.assertFalse(self.mini.attempts)
        self.assertEqual(self.local.attempts, [first, second])

    def test_cancel_waiting_turn_unblocks_its_queue_without_stopping_source(self):
        first = self.send(self.member("claude", flow="relay"), hold=True)
        self.client.event(first, "run")
        request = self.member("codex", first, flow="relay")
        waiting = self.send(request)
        self.waiting(waiting)
        queued = self.send(
            dict(
                op="send",
                jid=uid(),
                sid=request["sid"],
                provider="codex",
                project=str(self.project),
                prompt="独立追问",
                mode="ask",
            )
        )
        self.client.event(queued, "queued")
        self.assertFalse(self.local.attempts)
        self.client.command(dict(op="cancel", jid=waiting))
        self.client.event(waiting, "cancelled")
        self.client.event(queued, "done")
        self.assertEqual(self.phase(first), "run")
        del self.mini.hold_from[first]
        self.client.idle()
        self.assertEqual(self.phase(first), "done")
        self.assertFalse(self.mini.cancellations or self.local.cancellations)
        self.assertEqual(self.local.attempts, [queued])

    def test_relay_receives_images_once_even_when_the_recipient_asks_a_question(self):
        image, document = dict(id=uid(), kind="image"), dict(id=uid(), kind="file")
        source = dict(blocks=[dict(kind="steer", state="sent", attachments=[image, document])])
        turn = dict(attachments=[])
        self.assertEqual(engine.team_flow.attachments_for(turn, [source]), [image, document])
        reply = dict(attachments=[document], questionSource=uid())
        self.assertEqual(engine.team_flow.attachments_for(reply, [source]), [document])

    def test_only_acknowledged_guidance_and_its_attachments_reach_the_next_member(self):
        source = self.member("codex", flow="relay")
        accepted, rejected = uid(), uid()
        self.local.steer = lambda jid, mid, frame: mid == accepted
        first = self.send(source, hold=True)
        self.client.event(first, "run", lambda row: row["canSteer"])
        final = self.send(self.member("claude", first, flow="relay"))
        self.waiting(final)
        for mid, prompt, body in (
            (accepted, "调整方向甲", "收到的附件正文"),
            (rejected, "调整方向乙", "未送达的附件正文"),
        ):
            path = self.root / (mid + ".txt")
            path.write_text(body)
            self.client.command(
                dict(
                    op="send",
                    sid=source["sid"],
                    botID=source["botID"],
                    project=str(self.project),
                    provider="codex",
                    steerTo=first,
                    jid=mid,
                    prompt=prompt,
                    mode="ask",
                    attachments=[
                        dict(kind="file", id=mid, path=str(path), name=path.name)
                    ],
                )
            )
        self.client.event(
            first,
            "run",
            lambda row: any(
                b["id"] == rejected and b["state"] == "error" for b in row["blocks"]
            ),
        )
        self.local.frames[first].append(
            (
                "ok",
                500,
                [
                    init(source["sid"]),
                    dict(type="steer_ack", id=accepted, accepted=True),
                    result(source["sid"], "已调整"),
                ],
            )
        )
        del self.local.hold_from[first]
        self.client.idle()
        self.assertEqual(self.phase(final), "done")
        self.assertEqual(
            [a["id"] for a in self.client.turns[final]["attachments"]], [accepted]
        )
        text = self.text(final)
        self.assertIn("调整方向甲", text)
        self.assertEqual(text.count("收到的附件正文"), 1)
        self.assertNotIn("调整方向乙", text)
        self.assertNotIn("未送达的附件正文", text)
        self.assertEqual(self.local.attempts, [first])
        self.assertEqual(self.mini.attempts, [final])

    def test_cancel_source_ends_waiting_relay_without_a_second_dispatch(self):
        first = self.send(self.member("claude", flow="relay"), hold=True)
        self.client.event(first, "run")
        second = self.send(self.member("codex", first, flow="relay"))
        self.waiting(second)
        self.client.command(dict(op="cancel", jid=first))
        self.client.idle()
        self.assertEqual(self.phase(first), "cancelled")
        self.assertIn(self.phase(second), {"error", "cancelled"})
        self.assertFalse(self.local.attempts)
        self.assertEqual(self.mini.cancellations, [first])

    def test_reject_foreign_missing_or_duplicate_sources_before_dispatch(self):
        first = self.send(self.member("codex"), answer="仅限本组")
        self.client.idle()
        other = self.root / "另一项目"
        other.mkdir()
        for changes in (
            dict(groupID=uid()),
            dict(sid=self.client.turns[first]["sid"]),
            dict(teamFlow="relay"),
            dict(project=str(other)),
            dict(teamInputs=[uid()]),
            dict(teamInputs=[first, first]),
            dict(teamInputs="invalid"),
            dict(teamFlow="unknown"),
        ):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.client.command(self.member("claude", first) | changes)
        self.client.idle()
        self.assertFalse(self.mini.attempts)

    def test_interrupted_preview_stays_available_but_is_not_a_completed_delivery(self):
        author = self.send(self.member("codex", flow="review"), answer="仅完成一半")
        self.client.idle()
        source = self.client.turns[author]
        source.update(
            interrupted=True, merge="preview", error="请求中断",
            files=[dict(path="partial.bin", binary=True, kind="added", plus=0, minus=0)],
        )
        self.client.save(source)
        self.client.stop()
        self.start()
        self.client.restore()
        reviewer = self.send(self.member("claude", author, flow="review"))
        self.client.idle()
        self.assertEqual(self.phase(reviewer), "error")
        self.assertFalse(self.mini.attempts)
        self.assertEqual(self.phase(author), "done")
        self.assertEqual(self.client.turns[author]["files"], source["files"])
        self.assertEqual(self.local.attempts, [author])

    def test_review_fans_out_after_producer_and_joins_independent_results(self):
        author = self.member("codex", flow="review", mode="edit", auto=False)
        self.local.edits[author["jid"]]["one.txt"] = b"change-not-in-project\n"
        first = self.send(author, answer="交付改动", hold=True)
        self.client.event(first, "run")
        left = self.send(self.member("claude", first, flow="review"), answer="独立检查甲", hold=True)
        right = self.send(self.member("agy", first, flow="review"), answer="独立检查乙", hold=True)
        lead = self.send(self.member("codex", first, left, right, flow="review"))
        for job in (left, right, lead):
            self.waiting(job)
        del self.local.hold_from[first]
        self.client.event(left, "run")
        self.client.event(right, "run")
        for job in (left, right):
            self.assertIn("交付改动", self.text(job))
            self.assertIn("+change-not-in-project", self.text(job))
            self.assertNotIn("独立检查", self.text(job))
        self.assertEqual(self.client.turns[left]["teamSnapshot"], self.client.turns[right]["teamSnapshot"])
        del self.local.hold_from[right]
        self.client.event(right, "done")
        self.assertEqual(self.phase(lead), "waiting")
        del self.mini.hold_from[left]
        self.client.idle()
        self.assertEqual(self.phase(lead), "done")
        body = self.text(lead)
        self.assertIn("分工_codex", body)
        self.assertIn("+change-not-in-project", body)
        self.assertNotIn("私有角色_claude", body)
        self.assertLess(body.index("独立检查甲"), body.index("独立检查乙"))
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")
        self.assertEqual(self.client.turns[first]["merge"], "preview")
        self.assertEqual(self.client.turns[lead]["teamMissing"], [])

    def test_successful_and_unavailable_providers_share_only_the_valid_evidence(self):
        first = self.send(self.member("codex"), answer="本机的检查记录")
        missing = self.send(self.member("deepseek"))
        last = self.send(self.member("claude", first, missing))
        self.client.idle()
        self.assertEqual(self.phase(missing), "error")
        self.assertNotIn(missing, self.local.attempts)
        self.assertIn("本机的检查记录", self.text(last))
        self.assertEqual(self.client.turns[last]["teamMissing"], [missing])
        self.assertEqual(self.mini.attempts, [last])

    def test_snapshot_mismatch_is_visible_after_external_edit(self):
        a = self.send(self.member("codex"), answer="初稿")
        self.client.idle()
        (self.project / "one.txt").write_text("edited\n")
        b = self.send(self.member("agy"), answer="改过的版本")
        c = self.send(self.member("claude", a, b))
        self.client.idle()
        self.assertNotEqual(self.client.turns[a]["teamSnapshot"], self.client.turns[b]["teamSnapshot"])
        self.assertIn("项目内容有差异", self.text(c))

    def test_retry_one_attempt_does_not_rewrite_existing_summary(self):
        one = self.member("codex")
        a = self.send(one, fail=True)
        b = self.send(self.member("agy"), answer="乙结论")
        lead = self.member("claude", a, b)
        c = self.send(lead)
        self.client.idle()
        new_a = self.send(dict(one, jid=uid()), answer="补发后的结论")
        self.client.idle()
        self.assertEqual(self.mini.attempts, [c])
        self.assertEqual(self.client.turns[c]["teamMissing"], [a])
        new_c = self.send(dict(lead, jid=uid(), teamInputs=[new_a, b]))
        self.client.idle()
        self.assertIn("补发后的结论", self.text(new_c))
        self.assertNotIn("补发后的结论", self.text(c))
        self.assertEqual(self.client.turns[new_c]["teamMissing"], [])
        self.assertEqual(self.local.attempts.count(b), 1)
        self.assertEqual(self.mini.attempts, [c, new_c])

    def test_relay_with_invalid_dependencies_rejected_before_any_dispatch(self):
        a = self.send(self.member("codex", flow="relay"), answer="任务说明")
        b = self.send(self.member("agy", a, flow="relay"), answer="执行记录")
        self.client.idle()
        for deps in ([b, a], [b]):
            with self.subTest(deps=deps), self.assertRaises(ValueError):
                self.client.command(self.member("claude", *deps, flow="relay"))
        self.assertFalse(self.mini.attempts)

    def test_only_unprepared_members_can_follow_a_later_clarification(self):
        for flow in ("review", "relay"):
            with self.subTest(flow=flow):
                author = self.member("codex", flow=flow)
                reply = dict(author, jid=uid(), questionSource=author["jid"])
                author["responseJID"] = reply["jid"]
                reader = self.member("agy", author["jid"], flow=flow)
                lead = self.member("claude", author["jid"], reader["jid"], flow=flow)
                turns = {row["jid"]: row for row in (author, reply, reader)}
                self.assertEqual(engine.team_flow.sources_for(lead, turns), [reply, reader])

                # The reader already received the old version before the answer.
                reader["_teamBrief"] = "原始交接"
                with self.assertRaises(ValueError):
                    engine.team_flow.sources_for(lead, turns)
                self.assertEqual(reader["teamInputs"], [author["jid"]])

                updated = self.member("agy", reply["jid"], flow=flow, sid=reader["sid"])
                turns[updated["jid"]] = dict(updated, _teamBrief="更新后的交接")
                lead["teamInputs"] = [reply["jid"], updated["jid"]]
                self.assertEqual(
                    engine.team_flow.sources_for(lead, turns), [reply, turns[updated["jid"]]]
                )

    def test_five_member_review_resumes_after_author_quota_exhaustion(self):
        author = self.member("codex", flow="review", mode="edit", auto=False)
        partial = dict(type="assistant", message=dict(
            id="draft", content=[dict(type="text", text="无效的半截初稿")]
        ))
        quota = dict(type="result", is_error=True, result="模拟执行者额度耗尽")
        self.local.frames[author["jid"]].append(
            ("interrupted", 200, [init(author["sid"]), partial, quota])
        )
        failed = self.send(author, hold=True)
        self.client.event(failed, "run")
        readers = [self.member(p, failed, flow="review") for p in ("claude", "agy", "grok")]
        blocked = [self.send(r) for r in readers]
        lead = self.member("codex", failed, *blocked, flow="review")
        old = self.send(lead)
        for jid in [*blocked, old]:
            self.waiting(jid)
        del self.local.hold_from[failed]
        self.client.idle()
        self.assertEqual(self.phase(failed), "error")
        self.assertIn("额度耗尽", self.client.turns[failed]["error"])
        self.assertTrue(any(b["body"] == "无效的半截初稿" for b in self.client.turns[failed]["blocks"]))
        for jid in [*blocked, old]:
            self.assertIn(self.phase(jid), {"error", "cancelled"})
            self.assertNotIn("_teamBrief", self.client.turns[jid])

        retry = dict(author, jid=uid())
        self.local.edits[retry["jid"]]["one.txt"] = b"new-candidate\n"
        current = self.send(retry, answer="补交候选甲")
        self.client.idle()
        self.assertEqual(self.phase(current), "done")
        self.assertEqual(self.local.attempts, [failed, current])
        self.assertFalse(self.mini.attempts)
        with self.assertRaises(ValueError):
            self.client.command(dict(lead, jid=uid(), teamInputs=[current, *blocked]))

        # Only the previously blocked steps receive new IDs. Hold the first
        # reviewer across a restart so completion order differs from input order.
        reviews = [dict(r, jid=uid(), teamInputs=[current]) for r in readers]
        answers = ["独立复核甲", "独立复核乙", "独立复核丙"]
        ids = [self.send(r, answer=a, hold=i == 0) for i, (r, a) in enumerate(zip(reviews, answers))]
        self.client.event(ids[0], "run")
        for jid in ids[1:]:
            self.client.event(jid, "done")
        summary = dict(lead, jid=uid(), teamInputs=[current, *ids])
        final = self.send(summary, answer="完整汇总")
        self.waiting(final)
        self.client.stop()
        self.start()
        self.client.restore()
        for msg in [retry, *reviews, summary]:
            self.client.command(msg)
        self.waiting(final)
        del self.mini.hold_from[ids[0]]
        self.client.idle()

        self.assertEqual(self.mini.attempts, [ids[0]])
        self.assertCountEqual(self.local.attempts, [failed, current, *ids[1:], final])
        for jid in [*ids, final]:
            row = self.client.turns[jid]
            self.assertEqual(row["phase"], "done", row["error"])
            self.assertEqual(row["teamInputs"], [current, *ids] if jid == final else [current])
            self.assertEqual(row["teamMissing"], [])
            body = self.text(jid)
            self.assertEqual(body.count("补交候选甲"), 1)
            self.assertEqual(body.count("+new-candidate"), 1)
            self.assertNotIn("无效的半截初稿", body)
            for answer in answers:
                self.assertEqual(body.count(answer), 1 if jid == final else 0)
        positions = [self.text(final).index(a) for a in answers]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(self.client.turns[old]["teamInputs"], [failed, *blocked])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")

    def test_live_engine_task_status_and_handoff_data_across_restart(self):
        first_msg = self.member("codex", flow="synthesis")
        first = self.send(first_msg, answer="甲的实测证据", hold=True)
        self.client.event(first, "run")
        second = self.send(self.member("agy", flow="synthesis"), answer="乙的实测证据")
        self.client.event(second, "done")
        lead_msg = self.member("claude", first, second, flow="synthesis")
        lead = self.send(lead_msg, answer="最终综合结论", hold=True)
        self.waiting(lead)

        # Query live status through the Engine lock while lead is waiting and first is running.
        lead_turn = self.client.turns[lead]
        binding = {
            "project_id": lead_turn["project"],
            "session_id": lead_turn["sid"],
            "task_id": lead_turn["jid"],
            "attempt_id": engine.team_flow.attempt_id_for(lead_turn),
            "call_id": uid(),
            "role": "summarizer",
        }
        waiting_status = engine.team_flow.handle(
            "task_status",
            {"include_sources": True, "include_summary": True},
            binding,
            engine=self.client,
        )
        self.assertEqual(waiting_status["status"], "ok")
        self.assertEqual(waiting_status["result"]["self"]["phase"], "waiting")
        self.assertFalse(waiting_status["result"]["summary"]["ready"])
        self.assertEqual(waiting_status["result"]["summary"]["pending_ids"], [first])
        self.assertEqual(waiting_status["result"]["summary"]["usable_count"], 1)

        # Restart preserves legacy queue recovery; releasing first lets lead enter run.
        self.client.stop()
        self.start()
        self.client.restore()
        self.waiting(lead)
        del self.local.hold_from[first]
        self.client.event(lead, "run")

        live_lead = self.client.turns[lead]
        ready_status = engine.team_flow.handle(
            "task_status",
            {"include_sources": True, "include_summary": True},
            {
                "project_id": live_lead["project"],
                "session_id": live_lead["sid"],
                "task_id": live_lead["jid"],
                "attempt_id": engine.team_flow.attempt_id_for(live_lead),
                "call_id": uid(),
                "role": "summarizer",
            },
            engine=self.client,
        )
        self.assertEqual(ready_status["status"], "ok")
        self.assertTrue(ready_status["result"]["summary"]["ready"])
        self.assertTrue(ready_status["result"]["summary"]["can_proceed"])
        self.assertEqual(ready_status["result"]["summary"]["usable_count"], 2)
        self.assertEqual(
            [s["task_id"] for s in ready_status["result"]["sources"]], [first, second]
        )

        del self.mini.hold_from[lead]
        self.client.idle()
        self.assertEqual(self.phase(lead), "done")


class StructuredTeamFlowTests(unittest.TestCase):
    def setUp(self):
        self.tf = engine.team_flow
        self.project = "/tmp/liny-synthetic-project"
        self.other_project = "/tmp/liny-other-project"
        self.group = uid()
        self.other_group = uid()

    def make_turn(self, **fields):
        jid = fields.pop("jid", uid())
        sid = fields.pop("sid", uid())
        base = {
            "jid": jid,
            "sid": sid,
            "project": self.project,
            "groupID": self.group,
            "teamFlow": "synthesis",
            "teamInputs": [],
            "provider": "codex",
            "model": "gpt-5",
            "liveModel": "gpt-5",
            "botID": uid(),
            "botName": "成员甲",
            "assignment": "检查接口",
            "mode": "edit",
            "phase": "run",
            "error": "",
            "merge": "none",
            "mergeError": "",
            "blocks": [],
            "attachments": [],
            "files": [],
            "written": [],
            "conflicts": [],
            "started": 100.0,
            "ended": 0,
            "_instruction": "SECRET_PRIVATE_INSTRUCTION",
            "_teamBrief": "SECRET_PRIVATE_BRIEF",
            "_apiOrigins": {"custom": "SECRET_ENDPOINT"},
        }
        base.update(fields)
        return base

    def make_binding(self, turn, *, role="host", attempt_id=None, call_id=None, **overrides):
        data = {
            "project_id": turn["project"],
            "session_id": turn["sid"],
            "task_id": turn["jid"],
            "attempt_id": attempt_id or self.tf.attempt_id_for(turn),
            "call_id": call_id or uid(),
            "role": role,
        }
        data.update(overrides)
        return data

    def test_state_transitions_and_invalid_moves(self):
        writable = self.make_turn(phase="waiting", mode="edit")
        for target in ("prepare", "upload", "run", "receive", "merge", "done"):
            res = self.tf.transition(writable, target, call_id=uid(), now=200.0)
            self.assertEqual(res["status"], "ok")
            self.assertTrue(res["result"]["changed"])
            self.assertEqual(writable["phase"], target)
        self.assertEqual(writable["ended"], 200.0)

        for forbidden in ("run", "error", "cancelled", "queued"):
            res = self.tf.transition(writable, forbidden, call_id=uid())
            self.assertEqual(res["status"], "error")
            self.assertEqual(res["error"]["code"], "invalid_transition")
            self.assertEqual(writable["phase"], "done")

        queued = self.make_turn(phase="waiting")
        skip = self.tf.transition(queued, "done")
        self.assertEqual(skip["status"], "error")
        self.assertEqual(skip["error"]["code"], "invalid_transition")
        self.assertEqual(queued["phase"], "waiting")

        unknown = self.tf.transition(queued, "bogus_phase")
        self.assertEqual(unknown["status"], "error")
        self.assertEqual(unknown["error"]["code"], "invalid_args")

        # Offline retry path stays valid for writable tasks.
        offline = self.make_turn(phase="upload")
        for target in ("offline", "run", "verify", "done"):
            res = self.tf.transition(offline, target)
            self.assertEqual(res["status"], "ok")

    def test_failure_recovery_and_stale_receipts(self):
        turn = self.make_turn(phase="run", _step="receive")
        first_attempt = self.tf.attempt_id_for(turn)

        failed = self.tf.transition(
            turn, "error", attempt_id=first_attempt, error="模拟接收失败", now=150.0
        )
        self.assertEqual(failed["status"], "ok")
        self.assertTrue(self.tf.is_recoverable(turn))

        # Without recover=True, error cannot move back to active phases.
        blocked = self.tf.transition(turn, "queued", attempt_id=first_attempt)
        self.assertEqual(blocked["status"], "error")
        self.assertEqual(blocked["error"]["code"], "invalid_transition")

        # Recovering with the old attempt ID is rejected as stale.
        bad_recover = self.tf.transition(turn, "queued", attempt_id=first_attempt, recover=True)
        self.assertEqual(bad_recover["status"], "error")
        self.assertEqual(bad_recover["error"]["code"], "stale_receipt")

        # Valid recovery advances attempt_id and retires the failed attempt.
        recovered = self.tf.transition(turn, "queued", recover=True)
        self.assertEqual(recovered["status"], "ok")
        second_attempt = recovered["result"]["attempt_id"]
        self.assertNotEqual(second_attempt, first_attempt)
        self.assertEqual(turn["phase"], "queued")
        self.assertEqual(turn["error"], "")
        self.assertEqual(turn["ended"], 0)
        self.assertEqual(recovered["result"]["recovery_count"], 1)

        # Any late receipt from the retired attempt is rejected and leaves state intact.
        for late_target in ("done", "error", "cancelled"):
            stale = self.tf.transition(turn, late_target, attempt_id=first_attempt)
            self.assertEqual(stale["status"], "error")
            self.assertEqual(stale["error"]["code"], "stale_receipt")
            self.assertEqual(turn["phase"], "queued")

        # Active attempt finishes cleanly; done task cannot recover.
        self.assertEqual(
            self.tf.transition(turn, "receive", attempt_id=second_attempt)["status"], "ok"
        )
        self.assertEqual(
            self.tf.transition(turn, "done", attempt_id=second_attempt, now=300.0)["status"],
            "ok",
        )
        cannot_recover = self.tf.transition(turn, "queued", recover=True)
        self.assertEqual(cannot_recover["status"], "error")
        self.assertEqual(cannot_recover["error"]["code"], "invalid_transition")

        # Cancelled task rejects late completions and cannot recover.
        cancelled = self.make_turn(phase="run")
        self.assertEqual(self.tf.transition(cancelled, "cancelled", now=210.0)["status"], "ok")
        late = self.tf.transition(cancelled, "done")
        self.assertEqual(late["status"], "cancelled")
        self.assertEqual(late["error"]["code"], "task_cancelled")
        self.assertEqual(cancelled["phase"], "cancelled")
        self.assertEqual(self.tf.transition(cancelled, "cancelled")["status"], "duplicate")
        self.assertEqual(
            self.tf.transition(cancelled, "queued", recover=True)["status"], "cancelled"
        )

    def test_duplicate_completion_and_call_id_idempotency(self):
        turn = self.make_turn(phase="run")
        attempt = self.tf.attempt_id_for(turn)
        cid = uid()
        files = [{"path": "a.py", "kind": "modified", "plus": 2, "minus": 1, "binary": False}]

        first = self.tf.transition(
            turn, "done", attempt_id=attempt, call_id=cid, files=files, now=400.0
        )
        self.assertEqual(first["status"], "ok")
        self.assertTrue(first["result"]["changed"])
        self.assertEqual(turn["ended"], 400.0)

        # Exact replay with same call_id returns duplicate without mutating timestamp.
        replay = self.tf.transition(
            turn, "done", attempt_id=attempt, call_id=cid, files=files, now=999.0
        )
        self.assertEqual(replay["status"], "duplicate")
        self.assertEqual(replay["call_id"], cid)
        self.assertFalse(replay["result"]["changed"])
        self.assertEqual(turn["ended"], 400.0)

        # Same call_id with different args fails with call_conflict.
        conflict = self.tf.transition(
            turn, "done", attempt_id=attempt, call_id=cid, files=[], now=999.0
        )
        self.assertEqual(conflict["status"], "error")
        self.assertEqual(conflict["error"]["code"], "call_conflict")

        # Second completion without call_id is idempotent when payload matches.
        second = self.tf.transition(turn, "done", attempt_id=attempt, files=files, now=999.0)
        self.assertEqual(second["status"], "duplicate")
        self.assertFalse(second["result"]["changed"])
        self.assertEqual(turn["ended"], 400.0)

        # Conflicting completion payload under a new call_id is rejected.
        bad = self.tf.transition(
            turn,
            "done",
            attempt_id=attempt,
            call_id=uid(),
            files=[{"path": "b.py", "kind": "added", "plus": 1, "minus": 0, "binary": False}],
        )
        self.assertEqual(bad["status"], "error")
        self.assertEqual(bad["error"]["code"], "completion_conflict")
        self.assertEqual(turn["files"], files)

    def test_read_only_task_attribute_and_prefix_isolation(self):
        # Explicit read_only=False wins even when text starts with "只读：".
        writable_with_prefix = self.make_turn(
            mode="edit", assignment="只读：但显式标记为可写任务", read_only=False
        )
        self.assertFalse(self.tf.is_read_only(writable_with_prefix))
        self.assertEqual(self.tf.effective_mode(writable_with_prefix), "edit")

        # Explicit read_only=True wins even when mode="edit" and assignment asks to edit.
        ro = self.make_turn(mode="edit", assignment="修改所有接口文件", read_only=True)
        self.assertTrue(self.tf.is_read_only(ro))
        self.assertEqual(self.tf.effective_mode(ro), "ask")

        # Legacy prefix only applies when allow_legacy_prefix=True and no explicit flag exists.
        legacy = self.make_turn(mode="edit", assignment="只读：复核旧任务")
        self.assertFalse(self.tf.is_read_only(legacy))
        self.assertTrue(self.tf.is_read_only(legacy, allow_legacy_prefix=True))

        # Validation rejects non-bool read_only, conflicting flags, write scopes and competition.
        for invalid in (
            dict(read_only="true"),
            dict(read_only=1),
            dict(read_only=True, readOnly=False),
            dict(read_only=True, writeScopes=["Backend/team_flow.py"]),
            dict(read_only=True, teamFlow="competition"),
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.tf.validate_task_attributes(self.make_turn(**invalid))

        with self.assertRaises(ValueError):
            self.tf.routing(
                dict(
                    jid=uid(),
                    groupID=self.group,
                    teamFlow="competition",
                    teamInputs=[],
                    verificationCommand="true",
                    read_only=True,
                )
            )
        with self.assertRaises(ValueError):
            self.tf.routing(
                dict(
                    jid=uid(),
                    groupID=self.group,
                    teamFlow="relay",
                    teamInputs=[],
                    read_only=True,
                    writeScopes=["a.txt"],
                )
            )
        routed = self.tf.routing(
            dict(jid=uid(), groupID=self.group, teamFlow="relay", teamInputs=[], read_only=True)
        )
        self.assertEqual(routed, {"teamFlow": "relay", "teamInputs": [], "readOnly": True})

        # Read-only tasks cannot enter receive/merge or complete with file edits.
        ro_turn = self.make_turn(phase="run", mode="edit", read_only=True)
        for bad_phase in ("receive", "merge"):
            res = self.tf.transition(ro_turn, bad_phase)
            self.assertEqual(res["status"], "error")
            self.assertEqual(res["error"]["code"], "read_only_violation")
        bad_files = self.tf.transition(
            ro_turn,
            "done",
            files=[{"path": "x.txt", "kind": "added", "plus": 1, "minus": 0, "binary": False}],
        )
        self.assertEqual(bad_files["status"], "error")
        self.assertEqual(bad_files["error"]["code"], "read_only_violation")
        self.assertEqual(self.tf.transition(ro_turn, "done")["status"], "ok")

    def test_role_permissions_for_host_planner_member_and_summarizer(self):
        expected = {
            "host": {
                "ask_user", "propose_team", "submit_plan", "send_message",
                "get_workspace", "get_context", "get_workflow", "task_status",
            },
            "planner": {
                "ask_user", "submit_plan",
                "get_workspace", "get_context", "get_workflow", "task_status",
            },
            "member": {
                "ask_user", "send_message",
                "get_workspace", "get_context", "get_workflow", "task_status",
            },
            "summarizer": {
                "ask_user",
                "get_workspace", "get_context", "get_workflow", "task_status",
            },
        }
        all_actions = expected["host"]
        for role, allowed in expected.items():
            for action in all_actions:
                self.assertEqual(self.tf.can_perform(role, action), action in allowed)
                if action in allowed:
                    self.assertEqual(self.tf.require_permission(role, action), role)
                else:
                    with self.assertRaises(PermissionError):
                        self.tf.require_permission(role, action)
        self.assertEqual(self.tf.normalize_role("worker"), "member")
        self.assertTrue(self.tf.can_perform("worker", "send_message"))
        self.assertFalse(self.tf.can_perform("worker", "submit_plan"))
        self.assertFalse(self.tf.can_perform("unknown", "task_status"))

    def test_task_status_permissions_isolation_and_idempotency(self):
        m1 = self.make_turn(
            botName="成员甲",
            provider="codex",
            phase="done",
            teamFlow="synthesis",
            teamSnapshot="snap-aaa111222333",
            blocks=[
                {"kind": "text", "body": "甲的有效结论", "state": "ok"},
                {"kind": "steer", "body": "已送达补充", "state": "sent"},
                {"kind": "steer", "body": "未送达草稿", "state": "error"},
                {"kind": "tool", "body": "cat secret", "state": "ok"},
            ],
            files=[{"path": "shared.py", "kind": "modified", "plus": 3, "minus": 1, "binary": False}],
            merge="preview",
            started=10.0,
            ended=20.0,
        )
        m2 = self.make_turn(
            botName="成员乙",
            provider="claude",
            phase="run",
            teamFlow="synthesis",
            read_only=True,
            teamSnapshot="snap-bbb444555666",
            started=15.0,
        )
        lead = self.make_turn(
            botName="汇总人",
            provider="agy",
            phase="run",
            teamFlow="synthesis",
            teamInputs=[m1["jid"], m2["jid"]],
            started=30.0,
        )
        foreign_group = self.make_turn(groupID=self.other_group, botName="他组成员")
        foreign_project = self.make_turn(project=self.other_project, botName="他项目成员")
        turns = {t["jid"]: t for t in (m1, m2, lead, foreign_group, foreign_project)}

        # Summarizer can query full sources and structured summary.
        sum_cid = uid()
        sum_binding = self.make_binding(lead, role="summarizer", call_id=sum_cid)
        sum_res = self.tf.handle(
            "task_status",
            {"include_sources": True, "include_summary": True},
            sum_binding,
            turns=turns,
        )
        self.assertEqual(sum_res["status"], "ok")
        self.assertEqual(sum_res["call_id"], sum_cid)
        payload = sum_res["result"]
        self.assertEqual(payload["version"], 1)
        self.assertEqual(payload["role"], "summarizer")
        self.assertEqual(payload["counts"]["total"], 3)
        self.assertEqual(payload["counts"]["read_only"], 1)
        self.assertEqual([t["task_id"] for t in payload["tasks"]], [m1["jid"], m2["jid"], lead["jid"]])
        self.assertEqual(len(payload["sources"]), 2)
        self.assertEqual(payload["sources"][0]["content"], [
            {"kind": "text", "text": "甲的有效结论"},
            {"kind": "steer", "text": "已送达补充"},
        ])
        self.assertFalse(payload["summary"]["ready"])
        self.assertEqual(payload["summary"]["pending_ids"], [m2["jid"]])
        self.assertTrue(payload["summary"]["snapshot_mismatch"])
        self.assertEqual(
            [item["kind"] for item in payload["context"]],
            ["task_status", "team_source", "team_source", "team_summary"],
        )
        for item in payload["context"]:
            self.assertEqual(item["source"], "team_flow")
            self.assertIn("data", item)

        # Ensure zero private fields or unsent steer/tool leakage in serialized payload.
        serialized = json.dumps(sum_res, ensure_ascii=False)
        for secret in (
            "SECRET_PRIVATE_INSTRUCTION",
            "SECRET_PRIVATE_BRIEF",
            "SECRET_ENDPOINT",
            "未送达草稿",
            "cat secret",
            foreign_group["jid"],
            foreign_project["jid"],
        ):
            self.assertNotIn(secret, serialized)

        # Duplicate call with same call_id & args returns duplicate with identical result.
        dup = self.tf.handle(
            "task_status",
            {"include_sources": True, "include_summary": True},
            sum_binding,
            turns=turns,
        )
        self.assertEqual(dup["status"], "duplicate")
        self.assertEqual(dup["result"], sum_res["result"])

        # Same call_id with different args returns call_conflict.
        conflict = self.tf.handle(
            "task_status", {"include_summary": False}, sum_binding, turns=turns
        )
        self.assertEqual(conflict["status"], "error")
        self.assertEqual(conflict["error"]["code"], "call_conflict")

        # Member cannot request summary or another task's sources, and gets redacted peer view.
        member_res = self.tf.handle(
            "task_status",
            {"include_summary": True},
            self.make_binding(m2, role="member"),
            turns=turns,
        )
        self.assertEqual(member_res["status"], "error")
        self.assertEqual(member_res["error"]["code"], "forbidden")

        member_other_src = self.tf.handle(
            "task_status",
            {"task_id": lead["jid"], "include_sources": True},
            self.make_binding(m2, role="member"),
            turns=turns,
        )
        self.assertEqual(member_other_src["status"], "error")
        self.assertEqual(member_other_src["error"]["code"], "forbidden")

        member_ok = self.tf.handle(
            "task_status", {}, self.make_binding(m2, role="worker"), turns=turns
        )
        self.assertEqual(member_ok["status"], "ok")
        self.assertEqual(member_ok["result"]["role"], "member")
        self.assertTrue(member_ok["result"]["self"]["read_only"])
        peer_m1 = next(t for t in member_ok["result"]["tasks"] if t["task_id"] == m1["jid"])
        self.assertNotIn("session_id", peer_m1)
        self.assertNotIn("attempt_id", peer_m1)

        # Planner cannot request summary.
        planner_turn = self.make_turn(
            _parent=lead["jid"], _planning=True, phase="run", groupID="", teamFlow=""
        )
        lead["_planner"] = {"jid": planner_turn["jid"], "sid": planner_turn["sid"], "member": {}}
        turns[planner_turn["jid"]] = planner_turn
        plan_denied = self.tf.handle(
            "task_status",
            {"include_summary": True},
            self.make_binding(planner_turn, role="planner"),
            turns=turns,
        )
        self.assertEqual(plan_denied["status"], "error")
        self.assertEqual(plan_denied["error"]["code"], "forbidden")

        # Source isolation: foreign group, foreign project, mismatched binding, spoofed args.
        for target_id in (foreign_group["jid"], foreign_project["jid"]):
            iso = self.tf.handle(
                "task_status",
                {"task_id": target_id},
                self.make_binding(lead, role="host"),
                turns=turns,
            )
            self.assertEqual(iso["status"], "error")
            self.assertEqual(iso["error"]["code"], "source_isolated")

        bad_proj = self.tf.handle(
            "task_status",
            {},
            self.make_binding(lead, role="host", project_id=self.other_project),
            turns=turns,
        )
        self.assertEqual(bad_proj["status"], "error")
        self.assertEqual(bad_proj["error"]["code"], "source_isolated")

        for spoof_key in ("role", "project_id", "session_id", "group_id", "attempt_id", "call_id"):
            spoof = self.tf.handle(
                "task_status",
                {spoof_key: "host"},
                self.make_binding(m2, role="member"),
                turns=turns,
            )
            self.assertEqual(spoof["status"], "error")
            self.assertEqual(spoof["error"]["code"], "invalid_args")

        # Stale attempt, terminal caller and deleted session are rejected cleanly.
        stale = self.tf.handle(
            "task_status",
            {},
            self.make_binding(lead, role="host", attempt_id="expired-attempt"),
            turns=turns,
        )
        self.assertEqual(stale["status"], "error")
        self.assertEqual(stale["error"]["code"], "stale_receipt")

        done_caller = self.tf.handle(
            "task_status", {}, self.make_binding(m1, role="member"), turns=turns
        )
        self.assertEqual(done_caller["status"], "error")
        self.assertEqual(done_caller["error"]["code"], "stale_receipt")

        deleted_caller = self.tf.handle(
            "task_status",
            {},
            self.make_binding(lead, role="host"),
            turns=turns,
            deleted_sessions={lead["sid"]},
        )
        self.assertEqual(deleted_caller["status"], "cancelled")

    def test_summary_data_for_competition_overlaps_and_subagent_pool(self):
        # Competition candidates with independent verifications and file overlap.
        c1 = self.make_turn(
            teamFlow="competition",
            verificationCommand="pytest",
            teamSnapshot="base-snap-123456",
            phase="done",
            blocks=[{"kind": "text", "body": "候选甲方案", "state": "ok"}],
            files=[{"path": "app.py", "kind": "modified", "plus": 5, "minus": 2, "binary": False}],
            merge="preview",
            verifications=[
                {
                    "id": uid(),
                    "command": "pytest",
                    "state": "passed",
                    "source": "src-1",
                    "host": "macbook",
                    "output": "ok",
                    "exitCode": 0,
                    "started": 1.0,
                    "ended": 2.0,
                }
            ],
            started=1.0,
        )
        c2 = self.make_turn(
            teamFlow="competition",
            verificationCommand="pytest",
            teamSnapshot="base-snap-123456",
            phase="done",
            blocks=[{"kind": "text", "body": "候选乙方案", "state": "ok"}],
            files=[{"path": "app.py", "kind": "modified", "plus": 9, "minus": 1, "binary": False}],
            merge="preview",
            verifications=[
                {
                    "id": uid(),
                    "command": "pytest",
                    "state": "failed",
                    "source": "src-2",
                    "host": "macbook",
                    "output": "fail",
                    "exitCode": 1,
                    "started": 1.0,
                    "ended": 3.0,
                }
            ],
            started=2.0,
        )
        turns = {c1["jid"]: c1, c2["jid"]: c2}
        comp_sum = self.tf.summary_data(c1, turns)
        self.assertEqual(comp_sum["flow"], "competition")
        self.assertTrue(comp_sum["ready"])
        self.assertFalse(comp_sum["snapshot_mismatch"])
        self.assertEqual(len(comp_sum["overlaps"]), 1)
        self.assertEqual(comp_sum["overlaps"][0]["path"], "app.py")
        self.assertEqual(comp_sum["sources"][0]["verification"]["exit_code"], 0)
        self.assertEqual(comp_sum["sources"][1]["verification"]["state"], "failed")

        # Parent turn with task pool (_seats + _children + subagent cards).
        member_a, member_b = uid(), uid()
        child_a_jid, child_b_jid = uid(), uid()
        parent = self.make_turn(
            groupID="",
            teamFlow="",
            phase="run",
            _step="delegate",
            _seats=[{"provider": "codex", "model": "gpt-5"}],
            _hostShare="负责最终整合与全量验证",
            _children=[
                {
                    "jid": child_a_jid,
                    "sid": uid(),
                    "seat": 0,
                    "member": {
                        "memberID": member_a,
                        "provider": "codex",
                        "model": "gpt-5",
                        "assignment": "实现核心模块",
                        "dependencies": [],
                        "writeScopes": ["Backend/team_flow.py"],
                    },
                },
                {
                    "jid": child_b_jid,
                    "sid": uid(),
                    "member": {
                        "memberID": member_b,
                        "provider": "claude",
                        "model": "sonnet",
                        "assignment": "核对契约文档",
                        "read_only": True,
                        "dependencies": [member_a],
                        "writeScopes": [],
                    },
                },
            ],
            blocks=[
                {
                    "id": child_a_jid,
                    "kind": "subagent",
                    "body": "实现核心模块",
                    "name": "gpt-5",
                    "provider": "codex",
                    "state": "ok",
                    "detail": "已完成核心改造",
                    "memberID": member_a,
                    "crewStatus": "已完成",
                    "mergeState": "merged",
                    "changedPaths": ["Backend/team_flow.py"],
                },
                {
                    "id": child_b_jid,
                    "kind": "subagent",
                    "body": "核对契约文档",
                    "name": "sonnet",
                    "provider": "claude",
                    "state": "busy",
                    "detail": "",
                    "memberID": member_b,
                    "crewStatus": "执行中",
                    "mergeState": "none",
                    "changedPaths": [],
                },
            ],
        )
        pool_turns = {parent["jid"]: parent}
        res = self.tf.handle(
            "task_status",
            {"member_id": member_b, "include_summary": True},
            self.make_binding(parent, role="host"),
            turns=pool_turns,
        )
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["result"]["flow"], "pool")
        self.assertEqual(res["result"]["target"]["member_id"], member_b)
        self.assertTrue(res["result"]["target"]["read_only"])
        self.assertEqual(res["result"]["summary"]["host_share"], "负责最终整合与全量验证")
        self.assertEqual(res["result"]["summary"]["usable_count"], 1)
        self.assertEqual(res["result"]["summary"]["pending_ids"], [child_b_jid])

    def test_handoff_data_respects_awaiting_question_and_relay_rules(self):
        author = self.make_turn(
            teamFlow="relay",
            phase="done",
            _explicitQuestion=True,
            questionOnly=True,
            questions=[{"id": "q1", "question": "确认路径？", "options": ["A", "B"]}],
            blocks=[{"kind": "text", "body": "确认路径？", "state": "ok"}],
        )
        follower = self.make_turn(
            teamFlow="relay",
            phase="waiting",
            teamInputs=[author["jid"]],
        )
        turns = {author["jid"]: author, follower["jid"]: follower}
        handoff = self.tf.handoff_data(follower, turns)
        self.assertFalse(handoff["summary"]["ready"])
        self.assertFalse(handoff["can_proceed"])
        self.assertEqual(handoff["summary"]["pending_ids"], [author["jid"]])

        # Once the author session is deleted with a pending question, it resolves as cancelled.
        deleted_handoff = self.tf.handoff_data(
            follower, turns, deleted_sessions={author["sid"]}
        )
        self.assertTrue(deleted_handoff["summary"]["ready"])
        self.assertFalse(deleted_handoff["can_proceed"])
        self.assertEqual(deleted_handoff["summary"]["cancelled_count"], 1)
        self.assertIn("接力未继续", deleted_handoff["block_reason"])


if __name__ == "__main__":
    unittest.main()
