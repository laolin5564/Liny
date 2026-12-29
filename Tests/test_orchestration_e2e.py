"""End-to-end tests for layered input, structured actions, continuity and cost.

Run tools/check.sh test_orchestration_e2e. All integrated assertions are mandatory.
The compatibility decorator is exercised only by the fixture integrity self-test.
"""

from __future__ import annotations

import json
import os
import sys
import threading
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from orchestration_fixtures import (
    ALL_BUILTIN_PROVIDERS,
    CONTROL_ACTIONS,
    ContractGapError,
    FakeControlBroker,
    FixtureFaultError,
    OrchestrationHarness,
    build_request,
    collect_a5_baseline,
    init_frame,
    pending_o12,
    provider_capabilities,
    result_frame,
    steer_ack_frame,
    text_delta_frames,
    uid,
)
import history_store  # The fixtures put Backend on the path.


def _steer_states(turn: dict) -> list[tuple[str, str]]:
    return [(b["id"], b["state"]) for b in turn.get("blocks", []) if b.get("kind") == "steer"]


def _subagent_cards(turn: dict) -> list[dict]:
    return [b for b in turn.get("blocks", []) if b.get("kind") == "subagent"]


class TestFixtureIntegrity(unittest.TestCase):
    """Verify the E2E harness, layered request schema, and fault classification."""

    def test_layered_request_contract_and_secret_isolation(self):
        req = build_request(
            user={"text": "推送上线吧", "attachments": []},
            runtime={"provider": "codex", "mode": "edit", "role": "host"},
            context=[
                {"source": "project_memory", "kind": "memory", "data": "不要自动推送远端"},
                {"source": "session_refs", "kind": "reference", "data": {"sid": uid()}},
            ],
            capabilities=provider_capabilities("codex", "edit"),
        )
        self.assertEqual(req["version"], 1)
        self.assertEqual(req["user"], {"text": "推送上线吧", "attachments": []})
        self.assertEqual(len(req["context"]), 2)
        self.assertEqual(
            [set(item.keys()) for item in req["context"]],
            [{"source", "kind", "data"}, {"source", "kind", "data"}],
        )
        self.assertIn("separate_instructions", req["capabilities"])

        with self.assertRaises(ValueError):
            build_request(
                user={"text": "hi", "attachments": []},
                runtime={"provider": "custom", "apiKey": "sk-secret"},
                context=[],
                capabilities={},
            )
        with self.assertRaises(ValueError):
            build_request(
                user={"text": "hi", "attachments": []},
                runtime={},
                context=[{"source": "only_source"}],
                capabilities={},
            )

    def test_pending_o12_distinguishes_contract_gap_from_fixture_fault(self):
        with patch.dict(os.environ, {"LINY_E2E_STRICT": "0"}):
            class _ProbeSuite(unittest.TestCase):
                @pending_o12("A1", "known pre-O12 gap")
                def test_known_gap(self):
                    raise ContractGapError("legacy prefix still present")

                @pending_o12("A1", "fixture runtime error must NOT be masked")
                def test_fixture_runtime_error(self):
                    raise FixtureFaultError("simulated fixture malfunction")

                @pending_o12("A1", "plain assertion error must NOT be masked")
                def test_plain_assertion_error(self):
                    self.assertEqual(1, 2)

        suite = unittest.defaultTestLoader.loadTestsFromTestCase(_ProbeSuite)
        result = unittest.TestResult()
        suite.run(result)
        self.assertEqual(len(result.expectedFailures), 1)
        self.assertEqual(len(result.errors), 1)
        self.assertEqual(len(result.failures), 1)
        self.assertFalse(result.wasSuccessful())

        with patch.dict(os.environ, {"LINY_E2E_STRICT": "1"}):
            class _StrictProbe(unittest.TestCase):
                @pending_o12("A1", "strict mode turns contract gap into real failure")
                def test_strict_gap(self):
                    raise ContractGapError("strict fail")

        strict_res = unittest.TestResult()
        unittest.defaultTestLoader.loadTestsFromTestCase(_StrictProbe).run(strict_res)
        self.assertEqual(len(strict_res.expectedFailures), 0)
        self.assertEqual(len(strict_res.failures), 1)

    def test_control_broker_idempotency_argument_conflict_and_role_gating(self):
        broker = FakeControlBroker()
        binding = {
            "project_id": "proj-1",
            "session_id": uid(),
            "task_id": uid(),
            "attempt_id": "attempt-1",
            "call_id": "call-ask-1",
            "role": "host",
        }
        first = broker.handle(
            "ask_user",
            {"questions": [{"id": "q1", "question": "发布到哪个环境？", "options": ["预发", "生产"]}]},
            binding,
        )
        self.assertEqual(first["status"], "waiting")
        self.assertEqual(first["call_id"], "call-ask-1")
        self.assertIsNone(first["error"])

        replay = broker.handle(
            "ask_user",
            {"questions": [{"id": "q1", "question": "发布到哪个环境？", "options": ["预发", "生产"]}]},
            binding,
        )
        self.assertEqual(replay["status"], "duplicate")
        self.assertEqual(replay["result"], first["result"])
        self.assertEqual(len(broker.calls), 1)

        conflict = broker.handle(
            "ask_user",
            {"questions": [{"id": "q1", "question": "更换了不同问题？", "options": ["A"]}]},
            binding,
        )
        self.assertEqual(conflict["status"], "error")
        self.assertIn("call_id", conflict["error"])

        member_binding = {**binding, "call_id": "call-propose-member", "role": "member"}
        denied = broker.handle("propose_team", {"task": "越权提案", "members": []}, member_binding)
        self.assertEqual(denied["status"], "error")
        self.assertIn("无权", denied["error"])

        self.assertEqual(len(CONTROL_ACTIONS), 8)

    def test_recorder_tracks_tool_declarations_and_layered_v1_requests(self):
        with OrchestrationHarness() as h:
            h.runner.declared_tools_by_provider["codex"] = [
                {
                    "name": "ask_user",
                    "description": "Ask user structured questions",
                    "inputSchema": {"type": "object", "properties": {"questions": {"type": "array"}}},
                }
            ]
            project = h.create_project("tool-decl-proj")
            sid = uid()
            jid = h.send(project, sid, "只读核对", provider="codex", mode="ask")
            h.finish(jid)
            rec = h.runner.metrics_for(jid)
            self.assertEqual(len(rec.tool_declarations), 1)
            self.assertEqual(rec.tool_declarations[0]["name"], "ask_user")
            self.assertGreater(rec.tool_declaration_bytes, 0)
            self.assertEqual(rec.layered["version"], 1)
            self.assertEqual(set(rec.layered.keys()), {"version", "user", "runtime", "context", "capabilities"})


class TestMetrics(unittest.TestCase):
    """Measure the current path. Pre-v1 results are recorded in docs/Contracts.md."""

    def test_records_a5_baseline_metrics_across_scenarios(self):
        baseline = collect_a5_baseline()
        self.assertIn("qa_ask_turn1_codex", baseline)
        self.assertIn("qa_ask_turn2_codex_no_tokens", baseline)
        self.assertIn("edit_turn1_claude", baseline)
        self.assertIn("edit_turn2_claude", baseline)
        self.assertIn("edit_turn1_codex", baseline)
        self.assertIn("doc_collab_swarm", baseline)

        # Token-emitting turn reports exact integer token & cache fields.
        qa1 = baseline["qa_ask_turn1_codex"]
        self.assertEqual(qa1["usage"]["input_tokens"], 120)
        self.assertEqual(qa1["usage"]["cached_tokens"], 40)
        self.assertEqual(qa1["usage"]["write_tokens"], 10)
        self.assertGreater(qa1["wire_user_total_bytes"], 0)

        # Token-less turn explicitly reports None rather than guessing/converting cost.
        qa2 = baseline["qa_ask_turn2_codex_no_tokens"]
        self.assertIsNone(qa2["usage"]["input_tokens"])
        self.assertIsNone(qa2["usage"]["cached_tokens"])
        self.assertGreater(qa2["user_text_bytes"], 0)

        # Swarm doc collaboration captures planner + worker + host dispatches.
        swarm_stats = baseline["doc_collab_swarm"]
        self.assertIn("planner", swarm_stats["roles"])
        self.assertIn("member", swarm_stats["roles"])
        self.assertIn("host", swarm_stats["roles"])
        self.assertGreaterEqual(swarm_stats["total_dispatches"], 4)


class TestA3ContinuityAndParallelism(unittest.TestCase):
    """Real-engine E2E scenarios for A3 continuity, concurrency, restart, and switching."""

    def test_live_answer_through_real_local_bridge_and_engine(self):
        from localrun import LocalRunner
        from control_bridge import WorkerClient
        with OrchestrationHarness() as h:
            jid, sid = uid(), uid()
            project = h.create_project("live-question")
            h.runner.blocked_jids.add(jid)
            h.send(project, sid, "  选择\n\n环境  ", provider="codex", jid=jid, mode="ask")
            h.engine.event(jid, "run")
            job = h.runner.jobs[jid]
            self.assertEqual(job["options"]["request"]["user"]["text"], "  选择\n\n环境  ")
            runner = LocalRunner(h.store)
            runner.bind_control(h.engine.handle_control)
            work = h.engine.runs / jid / ".local"
            work.mkdir(exist_ok=True)
            runner._open_bridge(jid, sid, job["options"], work)
            cid = "native-" + uid()
            try:
                with patch.object(h.runner, "complete", runner.complete, create=True), WorkerClient.from_work(work) as client:
                    args = dict(questions=[dict(id="one", question="选择", options=["甲","乙"], allow_free_text=False),
                                           dict(id="two", question="说明")])
                    result = client.request("ask_user", args, call_id=cid)
                    self.assertEqual(result["status"], "waiting", result)
                    self.assertEqual(client.request("get_workspace", {}, call_id=uid())["status"], "ok")
                    q1, q2 = h.engine.turns[jid]["questions"]
                    self.assertEqual(h.answer_question(jid, q2["id"], answer="补充")["message"], "")
                    self.assertEqual(h.answer_question(jid, q1["id"], choice="1")["message"], "")
                    with WorkerClient.from_work(work) as fresh:
                        reply = fresh.resume(cid, wait=1)
                    self.assertEqual(reply["status"], "ok", reply)
                    self.assertEqual(reply["result"]["answers"]["one"]["answer"], "乙")
                    self.assertEqual(reply["result"]["answers"]["two"]["answer"], "补充")
                    self.assertEqual(client.request("ask_user", args, call_id=cid)["status"], "duplicate")
                    self.assertEqual(client.request("ask_user", {}, call_id=cid)["status"], "error")
            finally:
                runner._close_bridge(jid)
                h.runner.blocked_jids.clear()
            turn = h.finish(jid)
            self.assertFalse(turn.get("responseJID"))
            self.assertEqual(h.runner.attempts, [jid])

    def test_fixed_plan_via_bound_planning_task(self):
        with OrchestrationHarness() as h:
            project = h.create_project("fixed-plan")
            h.runner.plan_reply = ""
            members = [dict(provider=p, memberID=uid()) for p in ("agy","grok")]
            receipts = []
            def plan(info, record):
                if record.role != "planner":
                    return
                args = dict(kind="fixed", host="验收", tasks=[
                    dict(id=str(i), assignment="负责文件"+str(i), agent=m["memberID"],
                         scopes=[str(i)+".txt"], after=[], read_only=False)
                    for i,m in enumerate(members)])
                cid = uid()
                for _ in range(2):
                    receipts.append(h.runner.control(info["jid"], "submit_plan", args, cid))
            h.runner.on_dispatch = plan
            jid = h.send(project, uid(), "修改两个文件", mode="edit", provider="codex",
                         members=members, agentPresets=[])
            turn = h.finish(jid)
            self.assertEqual([row["status"] for row in receipts], ["ok","duplicate"], receipts)
            self.assertEqual(len(_subagent_cards(turn)), 2)
            self.assertEqual(len(h.runner.attempts), 4)
            for rec in h.runner.records:
                self.assertEqual(rec.user_text_verbatim, "修改两个文件")

    def test_two_parallel_sessions_isolated_with_distinct_projects(self):
        with OrchestrationHarness() as h:
            proj_a = h.create_project("parallel-a", {"a.txt": "alpha\n"})
            proj_b = h.create_project("parallel-b", {"b.txt": "beta\n"})
            sid_a, sid_b = uid(), uid()
            jid_a, jid_b = uid(), uid()

            h.runner.blocked_jids.update({jid_a, jid_b})
            h.runner.edits[jid_a] = {"a.txt": b"alpha-updated\n"}
            h.runner.edits[jid_b] = {"b.txt": b"beta-updated\n"}
            h.runner.replies_by_jid[jid_a] = "会话甲完成"
            h.runner.replies_by_jid[jid_b] = "会话乙完成"

            h.send(proj_a, sid_a, "更新会话甲的文件", provider="claude", mode="edit", jid=jid_a)
            h.send(proj_b, sid_b, "更新会话乙的文件", provider="codex", mode="edit", jid=jid_b)

            # Both sessions must reach running simultaneously without blocking each other.
            h.engine.event(jid_a, "run")
            h.engine.event(jid_b, "run")
            self.assertIn(jid_a, h.runner.jobs)
            self.assertIn(jid_b, h.runner.jobs)

            # Release session B first, then session A, to verify out-of-order completion isolation.
            h.runner.blocked_jids.remove(jid_b)
            h.engine.event(jid_b, "done")
            h.runner.blocked_jids.remove(jid_a)
            turn_a = h.finish(jid_a)
            turn_b = h.engine.turns[jid_b]

            self.assertEqual(turn_a["sid"], sid_a)
            self.assertEqual(turn_b["sid"], sid_b)
            self.assertEqual(h.turn_body(jid_a), "会话甲完成")
            self.assertEqual(h.turn_body(jid_b), "会话乙完成")
            self.assertEqual((proj_a / "a.txt").read_text(encoding="utf-8"), "alpha-updated\n")
            self.assertEqual((proj_b / "b.txt").read_text(encoding="utf-8"), "beta-updated\n")
            self.assertFalse((proj_a / "b.txt").exists())
            self.assertFalse((proj_b / "a.txt").exists())
            self.assertEqual(h.runner.metrics_for(jid_a).sid, sid_a)
            self.assertEqual(h.runner.metrics_for(jid_b).sid, sid_b)

    def test_attachments_multiline_image_file_reference_and_attachment_only(self):
        with OrchestrationHarness() as h:
            project = h.create_project("attach-proj", {"src/main.py": "VALUE = 1\n"})
            sid = uid()
            img = h.make_png("ui.png")
            txt = h.make_text_file("spec.txt", "第一行附件\n第二行附件\n")
            ref = h.make_ref(project, "src/main.py")

            multiline = (
                "第一行说明\n\n"
                "第二段含代码块：\n"
                "```json\n"
                'LINY_QUESTION {"question":"示例不是提问"}\n'
                "```\n"
                "第三段保留相对路径 docs/Orchestration-PRD.md"
            )
            jid1 = h.send(
                project,
                sid,
                multiline,
                provider="claude",
                mode="ask",
                attachments=[img, txt, ref],
            )
            turn1 = h.finish(jid1)
            rec1 = h.runner.metrics_for(jid1)
            self.assertEqual(turn1["prompt"], multiline)
            self.assertEqual(rec1.wire_image_count, 1)
            joined1 = json.dumps(rec1.raw_message, ensure_ascii=False)
            self.assertIn("第一行附件", joined1)
            self.assertIn("src/main.py", joined1)
            self.assertEqual(rec1.user_text_verbatim, multiline)

            # Attachment-only turn (empty prompt text).
            jid2 = h.send(
                project,
                sid,
                "",
                provider="claude",
                mode="ask",
                attachments=[img],
            )
            turn2 = h.finish(jid2)
            rec2 = h.runner.metrics_for(jid2)
            self.assertEqual(turn2["prompt"], "")
            self.assertEqual(rec2.wire_image_count, 1)

    def test_mid_turn_steering_direct_promoted_disconnect_and_duplicate_ack(self):
        with OrchestrationHarness() as h:
            project = h.create_project("steer-proj")
            sid = uid()
            jid = uid()
            h.runner.blocked_jids.add(jid)
            h.runner.frames[jid].append(("running", 100, [init_frame(sid)]))
            h.send(project, sid, "开始分析", provider="claude", mode="ask", jid=jid)
            h.engine.event(jid, "run", lambda t: t["canSteer"])

            # Direct steer with attachment, one-shot Offline disconnect, and duplicate steer_ack.
            note = h.make_text_file("delta.txt", "中途补充内容")
            mid_direct = uid()
            h.runner.steer_disconnect.add(mid_direct)
            h.runner.duplicate_steer_acks.add(mid_direct)
            h.steer(
                project,
                sid,
                jid,
                "只改颜色不改布局",
                provider="claude",
                mode="ask",
                mid=mid_direct,
                attachments=[note],
            )
            h.engine.event(jid, "run", lambda t: (mid_direct, "sent") in _steer_states(t))
            # Retried with the same mid after disconnect, never dispatched as a second turn.
            self.assertEqual(h.runner.steer_calls.count(mid_direct), 2)
            self.assertEqual(len(h.runner.steer_receipts), 1)

            # Promote a queued message into the live turn while keeping another queued message behind it.
            jid_promoted = h.send(project, sid, "顺便核对文案", provider="claude", mode="ask")
            jid_queued = h.send(project, sid, "下一轮独立任务", provider="claude", mode="ask")
            h.engine.command({"op": "promote", "jid": jid_promoted, "steerTo": jid})
            # Replaying the same promote command must be idempotent.
            h.engine.command({"op": "promote", "jid": jid_promoted, "steerTo": jid})
            expected_steers = [(mid_direct, "sent"), (jid_promoted, "sent")]
            h.engine.event(jid, "run", lambda t: _steer_states(t) == expected_steers)

            # Stream text and finish parent, then let the remaining queued turn run.
            h.runner.frames[jid].append(("running", 300, text_delta_frames("引导已生效")))
            h.runner.frames[jid].append(("ok", 400, [result_frame(sid, "引导已生效")]))
            h.runner.blocked_jids.discard(jid)
            h.finish(jid)
            h.finish(jid_queued)

            self.assertEqual(h.runner.attempts, [jid, jid_queued])
            self.assertNotIn(jid_promoted, h.engine.turns)
            steer_recs = h.runner.steer_records(jid)
            self.assertGreaterEqual(len(steer_recs), 2)
            self.assertIn("中途补充内容", "\n".join(steer_recs[0].wire_text_parts))

    def test_question_duplicate_receipts_conflict_and_restart_recovery(self):
        with OrchestrationHarness() as h:
            project = h.create_project("question-restart-proj")
            sid = uid()
            h.runner.replies_by_sid[sid].append(
                "确认一下目标环境。\n"
                'LINY_QUESTION {"question":"发布到哪里？","options":["预发","生产"]}'
            )
            def ask(info, record):
                args = {"questions": [{"id": "env", "question": "发布到哪里？", "options": ["预发", "生产"]}]}
                self.assertEqual(h.runner.control(info["jid"], "ask_user", args)["status"], "waiting")
            h.runner.on_dispatch = ask
            jid = h.send(project, sid, "准备发布脚本", provider="claude", mode="ask")
            turn = h.finish(jid)
            h.runner.on_dispatch = None
            self.assertEqual(len(turn["questions"]), 1)

            qid = turn["questions"][0]["id"]
            req_id = "device-a/" + uid()

            # Block the continuation turn so we can test duplicate receipts AND engine restart mid-flight.
            h.runner.blocked_tags.add("host")
            receipt1 = h.answer_question(jid, qid, request_id=req_id, choice="0")
            self.assertEqual(receipt1["message"], "")

            # Duplicate receipt with identical args is idempotent (no second continuation turn).
            receipt2 = h.answer_question(jid, qid, request_id=req_id, choice="0")
            self.assertEqual(receipt2["message"], "")

            # Same requestID with conflicting answer must be rejected.
            conflict = h.answer_question(jid, qid, request_id=req_id, choice="1")
            self.assertNotEqual(conflict["message"], "")

            # Two-device race: another device trying to answer the same question with a new requestID is rejected.
            device_b = h.answer_question(jid, qid, request_id="device-b/" + uid(), choice="1")
            self.assertNotEqual(device_b["message"], "")

            child_jid = h.engine.turns[jid]["responseJID"]
            h.engine.event(child_jid, "run")

            # Restart engine mid-continuation and verify recovery without duplicating dispatch.
            h.restart()
            h.runner.blocked_tags.clear()
            child = h.finish(child_jid)
            self.assertEqual(child["questionSource"], jid)
            continuations = [
                t for t in h.engine.turns.values() if t.get("questionSource") == jid
            ]
            self.assertEqual([t["jid"] for t in continuations], [child_jid])
            self.assertEqual(h.runner.attempts.count(child_jid), 1)

            # Cross-turn requestID reuse must also be rejected after restart.
            h.runner.replies_by_sid[sid].append(
                'LINY_QUESTION {"question":"第二轮问题？","options":["A","B"]}'
            )
            jid2 = h.send(project, sid, "继续下一步", provider="claude", mode="ask")
            turn2 = h.finish(jid2)
            if turn2.get("questions"):
                cross = h.answer_question(jid2, turn2["questions"][0]["id"], request_id=req_id, choice="0")
                self.assertNotEqual(cross["message"], "")

    def test_docs_proposal_claim_pool_recycle_and_restart(self):
        with OrchestrationHarness() as h:
            project = h.create_project("proposal-swarm-proj")
            sid = uid()
            docs_proposal = (
                "已整理 PRD 与 TODO 文档。\n"
                "LINY_TEAM "
                + json.dumps(
                    {
                        "task": "并行完成端到端开发",
                        "docs": ["docs/Spec-PRD.md", "docs/Spec-TODO.md"],
                        "host": "整合代码并最终验收",
                    },
                    ensure_ascii=False,
                )
            )
            h.runner.replies_by_sid[sid].append(docs_proposal)
            (project / "docs").mkdir(exist_ok=True)
            for name in ("Spec-PRD.md", "Spec-TODO.md"):
                (project / "docs" / name).write_text("# spec")
            def propose(info, record):
                args = {"task": "并行完成端到端开发", "docs": ["docs/Spec-PRD.md", "docs/Spec-TODO.md"], "host": "整合"}
                self.assertEqual(h.runner.control(info["jid"], "propose_team", args)["status"], "ok")
            h.runner.on_dispatch = propose
            jid_prop = h.send(
                project,
                sid,
                "整理一份 PRD 和 TODO",
                provider="claude",
                mode="edit",
                agentPresets=[
                    {"provider": "claude", "model": ""},
                    {"provider": "codex", "model": ""},
                    {"provider": "agy", "model": ""},
                ],
            )
            prop_turn = h.finish(jid_prop)
            h.runner.on_dispatch = None
            self.assertIn("teamProposal", prop_turn)
            (project / "docs/Spec-PRD.md").unlink()

            # Unmerged / missing docs on disk must block starting the swarm pool.
            missing_receipt = h.control_proposal(jid_prop, "start")
            self.assertIn("docs/Spec-PRD.md", missing_receipt["message"])

            # Materialize docs on disk, then start with duplicate start commands.
            (project / "docs").mkdir(exist_ok=True)
            (project / "docs/Spec-PRD.md").write_text("# Spec PRD\n", encoding="utf-8")
            (project / "docs/Spec-TODO.md").write_text("# Spec TODO\n- [ ] T1\n- [ ] T2\n- [ ] T3\n", encoding="utf-8")

            h.runner.plan_reply = json.dumps(
                [
                    {"id": "T1", "assignment": "实现模块甲", "scopes": ["mod_a.py"]},
                    {"id": "T2", "assignment": "实现模块乙", "scopes": ["mod_b.py"]},
                    {"id": "T3", "assignment": "实现模块丙", "scopes": ["mod_c.py"]},
                    {"host": True, "assignment": "整合代码并最终验收"},
                ],
                ensure_ascii=False,
            )
            # Fail one agy attempt to verify pool recycle to another seat, and block one codex task for restart.
            h.runner.fail_status_by_provider["agy"].append("failed")
            h.runner.blocked_providers.add("agy")

            start1 = h.control_proposal(jid_prop, "start")
            start2 = h.control_proposal(jid_prop, "start")
            self.assertEqual(start1["message"], "")
            self.assertEqual(start2["message"], "")

            started_jid = h.engine.turns[jid_prop]["teamProposal"]["startedJID"]
            h.engine.event(
                started_jid,
                "run",
                lambda t: any(c.get("state") == "ok" for c in _subagent_cards(t)),
            )

            # Engine restart while the swarm pool is in flight.
            h.restart()
            h.runner.blocked_providers.clear()
            swarm_turn = h.finish(started_jid)

            self.assertTrue(swarm_turn.get("swarm"))
            cards = _subagent_cards(swarm_turn)
            self.assertEqual(len(cards), 3)
            self.assertEqual({c["state"] for c in cards}, {"ok"})
            # Only ONE swarm round was created despite duplicate start commands.
            rounds = [
                t for t in h.engine.turns.values() if t.get("proposalFrom") == jid_prop
            ]
            self.assertEqual([r["jid"] for r in rounds], [started_jid])
            # No member job was dispatched twice with the same jid.
            self.assertEqual(len(h.runner.attempts), len(set(h.runner.attempts)))

    def test_platform_switch_cross_provider_continuation_and_model_fallback(self):
        with OrchestrationHarness() as h:
            project = h.create_project("platform-switch-proj")

            # 1. Cross-platform switch in the same session: claude -> codex.
            sid = uid()
            h.runner.replies_by_sid[sid].append("Claude 的首轮架构结论")
            jid1 = h.send(project, sid, "分析项目结构", provider="claude", mode="ask")
            h.finish(jid1)

            jid2 = h.send(project, sid, "按上面的结论补充测试", provider="codex", mode="ask")
            turn2 = h.finish(jid2)
            rec2 = h.runner.metrics_for(jid2)
            self.assertEqual(turn2["provider"], "codex")
            self.assertEqual(turn2.get("_contextTurns"), [jid1])
            self.assertFalse(rec2.raw_options.get("resume"))
            # Context from claude turn 1 is carried to codex turn 2.
            self.assertIn("Claude 的首轮架构结论", str(rec2.layered["context"]))

            # 2. Automatic model fallback on quota failure: codex -> agy.
            sid_fb = uid()
            h.runner.fail_frame_by_provider["codex"].append(
                ("usage_limit", result_frame(sid_fb, "usage limit reached", is_error=True, subtype="error"))
            )
            h.runner.replies_by_sid[sid_fb].append("备用平台 Gemini 接管完成")
            jid_fb = h.send(
                project,
                sid_fb,
                "整理接口说明",
                provider="codex",
                mode="ask",
                model="gpt-5",
                modelFallback={
                    "order": [
                        {"provider": "codex", "model": "gpt-5"},
                        {"provider": "agy", "model": "gemini-2.5-pro"},
                    ],
                    "triggers": ["quota", "outage"],
                },
            )
            fb_turn = h.finish(jid_fb)
            self.assertEqual(fb_turn["provider"], "agy")
            self.assertEqual(fb_turn["fallback"]["actual"]["provider"], "agy")
            self.assertEqual(len(fb_turn["fallback"]["history"]), 1)
            self.assertEqual(fb_turn["fallback"]["history"][0]["reason"], "quota")
            self.assertEqual(fb_turn["fallback"]["history"][0]["outcome"], "completed")
            self.assertEqual(h.turn_body(jid_fb), "备用平台 Gemini 接管完成")


class TestLongConversationMemory(unittest.TestCase):
    """Earlier words reach every model, or can be looked up when they were left out."""

    def test_team_keeps_the_users_words_and_finds_what_was_left_out(self):
        with OrchestrationHarness() as h:
            project = h.create_project("long-team", {"a.txt": "a\n"})
            sid, other = uid(), uid()
            asks = [f"第{n}件事，把编号K{n:03d}的页面做成蓝底。" for n in range(1, 13)]
            members = [
                dict(provider=provider, memberID=uid(), assignment="只读：核对页面")
                for provider in ("codex", "agy")
            ]
            h.runner.reply_handler = lambda info, record: (
                f"{info['tag']} 说：端口定为 {record.user_text_verbatim[-13:-8]}。" + "内容整理如下。" * 400
            )

            def ask(session, text, **kwargs):
                return h.finish(h.send(project, session, text, provider="claude", mode="ask", **kwargs))

            ask(other, "另一个会话里的编号K001要保密")
            for text in asks:
                ask(sid, text, members=[dict(m) for m in members], agentPresets=[])

            seen, found = [], {}

            def look(info, record):
                def history(query):
                    reply = h.runner.control(
                        info["jid"], "get_context", {"kinds": ["history"], "query": query}
                    )
                    self.assertEqual(reply["status"], "ok", reply)
                    return reply["result"]

                seen.append((record.role, info["options"]["request"]))
                found[info["tag"]] = [history("K001"), history("第 2 轮"), history("数据库迁移")]

            h.runner.on_dispatch = look
            ask(sid, "继续", members=[dict(m) for m in members], agentPresets=[])
            workers = [request for role, request in seen if role == "member"]
            self.assertEqual(len(workers), 2)
            for request in workers:
                context = json.dumps(request["context"], ensure_ascii=False)
                for text in asks:
                    self.assertIn(text, context)
                self.assertNotIn("要保密", context)
                self.assertIn("用 get_context 查 history", request["runtime"]["instructions"])
            self.assertEqual(set(found), {"host", "codex", "agy"})
            for named, second, missing in found.values():
                first = named["fragments"][0]["data"]
                self.assertEqual((first["role"], first["text"], first["round"]), ("user", asks[0], 1))
                self.assertNotIn("要保密", json.dumps(named, ensure_ascii=False))
                # Replies are dropped from the history first. The lookup has all of them.
                self.assertEqual({row["data"]["round"] for row in second["fragments"]}, {2})
                self.assertEqual(
                    {row["data"]["provider"] for row in second["fragments"]},
                    {"", "claude", "codex", "agy"},
                )
                self.assertEqual(missing["fragments"], [])
                self.assertIn("此前共 12 轮", missing["meta"]["note"])

            # Rules stay the same from the first round on, or the CLI loses its prompt cache.
            seen.clear()
            h.runner.on_dispatch = lambda info, record: seen.append(info["options"]["request"])
            fresh = uid()
            ask(fresh, "你好")
            ask(fresh, "继续")
            first, second = (request["runtime"]["instructions"] for request in seen)
            self.assertEqual(first, second)

    def test_host_taking_over_reads_rounds_under_their_own_numbers(self):
        with OrchestrationHarness() as h:
            project = h.create_project("round-numbers")
            sid = uid()
            for n, provider in enumerate(("claude", "claude", "claude", "codex", "claude"), 1):
                h.finish(h.send(project, sid, f"第{n}件事", provider=provider, mode="ask"))
            jid = h.send(project, sid, "继续", provider="codex", mode="ask")
            self.assertEqual(len(h.finish(jid)["_contextTurns"]), 1)
            context = h.runner.metrics_for(jid).layered["context"]
            [history] = [item["data"] for item in context if item["source"] == "conversation_history"]
            said = {
                entry["text"]: entry["round"]
                for entry in history["entries"] if entry["origin"] == "user"
            }
            self.assertEqual(said, {"第5件事": 5})


class TestImportedConversation(unittest.TestCase):
    """Users are told that an imported record only goes back to the platform it came from."""

    ASKED, ANSWERED = "导入的提问：样例柜在三楼", "导入的答复：样例钥匙在抽屉"

    def open(self, h, project, source="codex"):
        sid = uid()
        rows = [dict(role="user", text=self.ASKED), dict(role="assistant", text=self.ANSWERED)]
        request = dict(sid=sid, project=str(project.resolve()), source=source, native=str(uuid4()))
        with patch.object(history_store, "_read", return_value=rows):
            self.assertIn("imported", history_store.capture(h.engine.root, None, request))
        return sid

    def told(self, record, *, imported, notice):
        sent = json.dumps(record.layered, ensure_ascii=False)
        for text in (self.ASKED, self.ANSWERED):
            self.assertEqual(text in sent, imported, record.layered["runtime"]["provider"])
        notices = [
            item["data"] for item in record.layered["context"]
            if item["source"] == history_store.IMPORT_SOURCE and item["kind"] == "notice"
        ]
        self.assertEqual(len(notices), int(notice))
        for text in notices:
            self.assertIn("从 ChatGPT · Codex 导入", text)

    def test_first_round_carries_the_record_to_its_own_platform_only(self):
        with OrchestrationHarness() as h:
            project = h.create_project("imported")
            found = {}

            def look(info, record):
                reply = h.runner.control(
                    info["jid"], "get_context", {"kinds": ["history"], "query": "样例"}
                )
                self.assertEqual(reply["status"], "ok", reply)
                found[record.layered["runtime"]["provider"]] = json.dumps(reply, ensure_ascii=False)

            h.runner.on_dispatch = look
            for provider in ("codex", "claude", "agy", "grok"):
                with self.subTest(provider=provider):
                    own = provider == "codex"
                    jid = h.send(
                        project, self.open(h, project), "继续", provider=provider, importSource="codex"
                    )
                    h.finish(jid)
                    self.told(h.runner.metrics_for(jid), imported=own, notice=not own)
                    self.assertEqual(self.ANSWERED in found[provider], own)

    def test_taking_over_brings_the_liny_rounds_and_says_what_is_missing(self):
        with OrchestrationHarness() as h:
            project = h.create_project("imported-takeover")
            sid = self.open(h, project)

            def ask(text, provider, **kwargs):
                jid = h.send(project, sid, text, provider=provider, importSource="codex", **kwargs)
                h.finish(jid)
                return h.runner.metrics_for(jid)

            self.told(ask("在 Liny 里的第一问", "codex"), imported=True, notice=False)
            taken = ask("换个平台继续", "claude")
            self.told(taken, imported=False, notice=True)
            self.assertIn("在 Liny 里的第一问", json.dumps(taken.layered, ensure_ascii=False))
            # The resumed session was told already.
            self.told(ask("再继续", "claude"), imported=False, notice=False)
            seen = []
            h.runner.on_dispatch = lambda info, record: seen.append(record)
            ask("一起看看", "codex", agentPresets=[], members=[
                dict(provider="agy", memberID=uid(), assignment="只读：核对页面")
            ])
            [member] = [record for record in seen if record.role == "member"]
            self.told(member, imported=False, notice=False)

    def test_automatic_fallback_leaves_the_record_behind(self):
        with OrchestrationHarness() as h:
            project = h.create_project("imported-fallback")
            sid = self.open(h, project)
            h.runner.fail_frame_by_provider["codex"].append(
                ("usage_limit", result_frame(sid, "usage limit reached", is_error=True, subtype="error"))
            )
            jid = h.send(
                project, sid, "继续", provider="codex", model="gpt-5", importSource="codex",
                modelFallback=dict(
                    order=[
                        dict(provider="codex", model="gpt-5"),
                        dict(provider="agy", model="gemini-2.5-pro"),
                    ],
                    triggers=["quota"],
                ),
            )
            self.assertEqual(h.finish(jid)["provider"], "agy")
            first, second = h.runner.records_by_jid[jid]
            self.told(first, imported=True, notice=False)
            self.told(second, imported=False, notice=True)


class TestA4CapabilityAndNoToolDegradation(unittest.TestCase):
    """Verify disabled external MCP, no-tool custom API fallback, and legacy restore."""

    def test_disabled_desktop_and_browser_mcp_keeps_orchestration_working(self):
        with OrchestrationHarness(
            tools_config={
                "enabled": False,
                "servers": [
                    {
                        "id": "desktop",
                        "name": "Desktop",
                        "command": "/usr/bin/false",
                        "args": [],
                        "providers": ["claude", "codex"],
                        "enabled": False,
                    },
                    {
                        "id": "browser",
                        "name": "Browser",
                        "command": "/usr/bin/false",
                        "args": [],
                        "providers": ["claude", "codex"],
                        "enabled": False,
                    },
                ],
                "macbook_commands": False,
            }
        ) as h:
            project = h.create_project("mcp-off-proj")
            sid = uid()
            jid = h.send(project, sid, "检查 app.py 逻辑", provider="claude", mode="agent")
            turn = h.finish(jid)
            rec = h.runner.metrics_for(jid)
            self.assertFalse(rec.raw_options.get("mcp", False))
            self.assertEqual(rec.leaked_markers["mcp_cli_command"], 0)
            self.assertEqual(turn["phase"], "done")

    def test_custom_api_no_tools_degradation_and_credential_isolation(self):
        secret_key = "sk-" + "synthetic-secret-never-leak-999"
        custom_profile = {
            "id": "sim-notools",
            "title": "无工具自定义端点",
            "protocol": "openai",
            "baseURL": "https://example.invalid/v1",
            "apiKey": secret_key,
            "models": ["sim-chat-1"],
            "stream": True,
            "tools": False,
        }
        with OrchestrationHarness(
            enabled=[*ALL_BUILTIN_PROVIDERS, "sim-notools"],
            custom_providers=[custom_profile],
        ) as h:
            project = h.create_project("notools-proj")
            sid = uid()

            # Non-ask modes must fail explicitly when the provider declares tools=False.
            with self.assertRaises(ValueError):
                h.send(project, sid, "直接改代码", provider="sim-notools", mode="edit", model="sim-chat-1")

            # Ask mode degrades cleanly to natural-language Q&A with private profile channel.
            h.runner.replies_by_sid[sid].append("无工具端点的纯文本答复")
            jid = h.send(project, sid, "解释一下架构", provider="sim-notools", mode="ask", model="sim-chat-1")
            turn = h.finish(jid)
            rec = h.runner.metrics_for(jid)
            self.assertEqual(h.turn_body(jid), "无工具端点的纯文本答复")
            self.assertTrue(rec.had_private_profile)
            self.assertEqual(rec.tool_declarations, [])
            self.assertFalse(rec.layered["capabilities"]["tools"])
            self.assertFalse(rec.layered["capabilities"]["mcp"])
            self.assertEqual(rec.leaked_markers["mcp_cli_command"], 0)

            # Credential isolation: secret key must NEVER appear in options, turn.json, or events.
            self.assertNotIn(secret_key, json.dumps(rec.raw_options, ensure_ascii=False))
            turn_file = (h.store / "Runs" / jid / "turn.json").read_text(encoding="utf-8")
            self.assertNotIn(secret_key, turn_file)
            self.assertNotIn(secret_key, json.dumps(h.engine.history, ensure_ascii=False))

    def test_legacy_turn_record_restores_cleanly(self):
        with OrchestrationHarness() as h:
            project = h.create_project("legacy-restore-proj")
            sid = uid()
            jid = uid()
            stage = h.store / "Runs" / jid
            stage.mkdir(parents=True, exist_ok=True)
            legacy_turn = {
                "jid": jid,
                "sid": sid,
                "project": str(project),
                "prompt": "推送上线吧",
                "provider": "codex",
                "model": "",
                "effort": "",
                "mode": "ask",
                "auto": True,
                "attachments": [],
                "started": 1700000000.0,
                "accepted": 1700000001.0,
                "ended": 1700000005.0,
                "phase": "done",
                "error": "",
                "blocks": [{"id": "m1/0", "kind": "text", "body": "旧版已完成", "name": "", "state": "ok", "detail": ""}],
                "liveModel": "gpt-5",
                "native": str(uid()),
                "files": [],
                "conflicts": [],
                "written": [],
                "merge": "none",
                "mergeError": "",
                "branch": "",
                "fileCount": 0,
                "byteCount": 0,
                "inputTokens": 0,
                "outputTokens": 0,
                "cachedTokens": 0,
                "writeTokens": 0,
                "duration": 100,
                "steps": 1,
                "_step": "done",
                "_offset": 100,
                "_seq": 1,
                "_mid": "m1",
                "_initialized": True,
                "_result": True,
                "_batches": {},
            }
            (stage / "turn.json").write_text(json.dumps(legacy_turn, ensure_ascii=False), encoding="utf-8")

            h.restart()
            restored = h.engine.turns[jid]
            self.assertEqual(restored["prompt"], "推送上线吧")
            self.assertEqual(restored["phase"], "done")
            self.assertEqual(h.turn_body(jid), "旧版已完成")


class TestIntegratedAssertions(unittest.TestCase):
    """Post-O12 target contract assertions (A1, A2, A5).

    Each test verifies fixture health strictly first, then raises ContractGapError
    only on the target orchestration contract not yet integrated by O12.
    """

    def test_a1_push_online_user_channel_has_zero_injected_chars(self):
        with OrchestrationHarness() as h:
            project = h.create_project("target-a1-push")
            sid = uid()
            jid = h.send(project, sid, "推送上线吧", provider="codex", mode="edit")
            turn = h.finish(jid)
            self.assertEqual(turn["prompt"], "推送上线吧")

            rec = h.runner.metrics_for(jid)
            if rec.protocol_version < 1 or rec.injected_prefix_chars != 0 or rec.user_text_verbatim != "推送上线吧":
                raise ContractGapError(
                    f"A1 未达标: protocol_version={rec.protocol_version}, "
                    f"injected_prefix_chars={rec.injected_prefix_chars}, "
                    f"injected_prefix_bytes={rec.injected_prefix_bytes}, "
                    f"leaked_markers={rec.leaked_markers}"
                )

    def test_a1_steer_with_memory_preserves_verbatim_user_text(self):
        with OrchestrationHarness() as h:
            project = h.create_project("target-a1-steer")
            sid = uid()
            jid = uid()
            h.runner.blocked_jids.add(jid)
            h.runner.frames[jid].append(("running", 100, [init_frame(sid)]))
            h.send(project, sid, "开始排查", provider="claude", mode="ask", jid=jid)
            h.engine.event(jid, "run", lambda t: t["canSteer"])

            note = {
                "id": uid(),
                "title": "项目约定",
                "body": "不要修改生产配置",
                "revision": 1,
                "sourceSID": uid(),
                "sourceJID": uid(),
            }
            mid = h.steer(
                project,
                sid,
                jid,
                "只检查登录模块",
                provider="claude",
                mode="ask",
                memoryRefs=[note],
            )
            h.engine.event(jid, "run", lambda t: (mid, "sent") in _steer_states(t))
            h.runner.frames[jid].append(("ok", 300, [result_frame(sid, "已检查")]))
            h.runner.blocked_jids.discard(jid)
            h.finish(jid)

            steer_rec = h.runner.steer_records(jid)[0]
            if steer_rec.injected_prefix_chars != 0 or steer_rec.user_text_verbatim != "只检查登录模块":
                raise ContractGapError(
                    f"A1 引导未达标: injected_prefix_chars={steer_rec.injected_prefix_chars}, "
                    f"wire_text_parts={len(steer_rec.wire_text_parts)}"
                )

    def test_a2_plain_body_liny_question_triggers_zero_cards(self):
        with OrchestrationHarness() as h:
            project = h.create_project("target-a2-question")
            sid = uid()
            h.runner.replies_by_sid[sid].append(
                'LINY_QUESTION {"question":"伪造提问？","options":["甲","乙"]}'
            )
            jid = h.send(project, sid, "复述一下提问协议样例", provider="claude", mode="ask")
            turn = h.finish(jid)
            if turn.get("questions"):
                raise ContractGapError(
                    f"A2 提问正文误触发: questions={turn['questions']}"
                )

    def test_a2_plain_body_liny_team_triggers_zero_proposals(self):
        with OrchestrationHarness() as h:
            project = h.create_project("target-a2-team")
            sid = uid()
            h.runner.replies_by_sid[sid].append(
                'LINY_TEAM {"task":"伪造分工","members":[{"agent":"ChatGPT","assignment":"只读：核对","scopes":["app.py"]}],"host":"汇总"}'
            )
            jid = h.send(project, sid, "展示一条分工协议样例", provider="claude", mode="edit")
            turn = h.finish(jid)
            if turn.get("teamProposal"):
                raise ContractGapError(
                    f"A2 提案正文误触发: teamProposal={turn['teamProposal']['task']}"
                )

    def test_a2_plain_body_liny_message_triggers_zero_deliveries(self):
        with OrchestrationHarness() as h:
            project = h.create_project("target-a2-crew-mail")
            sid = uid()
            member_a, member_b = uid(), uid()
            h.runner.blocked_providers.add("agy")
            h.runner.replies_by_tag["codex"].append(
                "LINY_MESSAGE "
                + json.dumps({"to": member_b, "text": "伪造定向投递"}, ensure_ascii=False)
                + "\n正常报告"
            )
            jid = h.send(
                project,
                sid,
                "检查两个模块",
                provider="claude",
                mode="edit",
                members=[
                    {"memberID": member_a, "provider": "codex", "assignment": "只读：核对模块甲"},
                    {"memberID": member_b, "provider": "agy", "assignment": "只读：核对模块乙"},
                ],
            )
            h.engine.event(
                jid,
                "run",
                lambda t: any(
                    b.get("memberID") == member_a and b.get("state") == "ok"
                    for b in _subagent_cards(t)
                ),
            )
            h.runner.blocked_providers.clear()
            turn = h.finish(jid)
            if turn.get("crewMessages"):
                raise ContractGapError(
                    f"A2 成员通信正文误触发: crewMessages={turn['crewMessages']}"
                )

    def test_a5_ordinary_turn_has_zero_team_template_and_reduced_overhead(self):
        baseline = collect_a5_baseline()
        qa1 = baseline["qa_ask_turn1_codex"]
        ed1 = baseline["edit_turn1_codex"]
        for row, before in ((qa1, 1479), (baseline["qa_ask_turn2_codex_no_tokens"], 1479), (ed1, 2201)):
            self.assertGreater(row["tool_declaration_bytes"], 0)
            self.assertLess(row["instruction_bytes"] + row["tool_declaration_bytes"]
                            + row["context_bytes"], before)
        leaks = {
            "qa_LINY_TEAM": qa1["leaked_markers"]["LINY_TEAM"],
            "edit_LINY_TEAM": ed1["leaked_markers"]["LINY_TEAM"],
            "edit_prd_todo_template": ed1["leaked_markers"]["prd_todo_template"],
            "edit_mcp_cli_command": ed1["leaked_markers"]["mcp_cli_command"],
            "qa_injected_bytes": qa1["injected_prefix_bytes"],
            "edit_injected_bytes": ed1["injected_prefix_bytes"],
        }
        if (
            leaks["qa_LINY_TEAM"] > 0
            or leaks["edit_LINY_TEAM"] > 0
            or leaks["edit_prd_todo_template"] > 0
            or leaks["edit_mcp_cli_command"] > 0
            or leaks["qa_injected_bytes"] > 0
            or leaks["edit_injected_bytes"] > 0
        ):
            raise ContractGapError(f"A5 普通轮仍含固定协作模板或前缀注入: {leaks}")


if __name__ == "__main__":
    unittest.main()
