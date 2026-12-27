"""Offline integration tests for team dependencies in the durable Engine queues."""

from __future__ import annotations

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, init, result, uid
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


if __name__ == "__main__":
    unittest.main()
