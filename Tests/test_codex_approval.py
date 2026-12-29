"""Offline approval mapping tests with synthetic Codex app-server messages."""

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from codex_approval import (
    ERR_CANCELLED,
    ERR_INVALID_PARAMS,
    ERR_UNSUPPORTED,
    LEGACY_CAPABILITIES,
    QuestionAdapter,
    build_reply,
    is_approval_method,
    is_question_method,
    prepare,
    prepare_approval,
    prepare_question,
    stable_question_id,
)


COMMAND = "item/commandExecution/requestApproval"
FILES = "item/fileChange/requestApproval"
PERMISSIONS = "item/permissions/requestApproval"
MCP = "mcpServer/elicitation/request"
QUESTION = "item/tool/requestUserInput"


class ApprovalTests(unittest.TestCase):
    def mapping(self, method, params, item=None):
        card, results = prepare(method, params, item)
        self.assertEqual(set(card), {"title", "detail", "choices"})
        self.assertTrue(card["title"])
        self.assertTrue(card["choices"])
        self.assertEqual([c["id"] for c in card["choices"]], list(results))
        for choice in card["choices"]:
            self.assertRegex(choice["id"], r"^[a-zA-Z0-9_]+$")
            self.assertTrue(choice["label"])
        json.dumps([card, results])
        return card, results

    def test_explicit_decisions_keep_order_and_do_not_broaden_access(self):
        choices = ["accept", "cancel"]
        card, results = self.mapping(
            COMMAND,
            {
                "reason": "需要访问网页",
                "cwd": "/demo",
                "command": "curl https://example.test",
                "availableDecisions": choices,
                "proposedExecpolicyAmendment": ["curl"],
            },
        )
        self.assertEqual(list(results.values()), [{"decision": s} for s in choices])
        for value in ("需要访问网页", "/demo", "curl https://example.test"):
            self.assertIn(value, card["detail"])
        self.assertIsNone(prepare(COMMAND, {"availableDecisions": []}))
        self.assertIsNone(prepare(COMMAND, {"availableDecisions": ["unknown"]}))

    def test_server_offered_rules_round_trip(self):
        prefix = {"execpolicy_amendment": ["echo", "two words"]}
        rule = {"network_policy_amendment": {"host": "example.test", "action": "deny"}}
        choices = [
            "accept",
            {"acceptWithExecpolicyAmendment": prefix},
            {"applyNetworkPolicyAmendment": rule},
            "decline",
        ]
        card, results = self.mapping(
            COMMAND,
            {
                "availableDecisions": choices,
                "networkApprovalContext": {"host": "example.test", "protocol": "https"},
            },
        )
        self.assertEqual(list(results.values()), [{"decision": s} for s in choices])
        self.assertIn("echo 'two words'", card["detail"])
        self.assertIn("始终拒绝", card["detail"])
        self.assertIn("example.test", card["detail"])

    def test_only_needed_item_fields_and_masked_headers(self):
        card, results = self.mapping(
            COMMAND,
            {
                "kind": "writeStdin",
                "additionalPermissions": {"network": {"enabled": True}},
            },
            {
                "command": (
                    "API_KEY='mock key' curl -H 'Authorization: Bearer mock-credential' "
                    "https://user:mock-credential@example.test/?token=mock-query"
                ),
                "aggregatedOutput": "mock output",
            },
        )
        self.assertIn("终端输入", card["title"])
        self.assertIn("互联网", card["detail"])
        self.assertIn("curl", card["detail"])
        self.assertNotIn("mock", str(card))
        self.assertEqual(results["session"], {"decision": "acceptForSession"})
        self.assertEqual(results["decline"], {"decision": "decline"})

    def test_file_approval_shows_targets_without_patch_contents(self):
        card, results = self.mapping(
            FILES,
            {"grantRoot": "/example"},
            {
                "changes": [
                    {
                        "path": "previous.md",
                        "kind": {"type": "update", "move_path": "next.md"},
                        "diff": "private patch",
                    }
                ]
            },
        )
        for value in ("/example", "previous.md", "next.md"):
            self.assertIn(value, card["detail"])
        self.assertNotIn("private patch", card["detail"])
        self.assertEqual(results["accept"], {"decision": "accept"})
        self.assertEqual(results["session"], {"decision": "acceptForSession"})

    def test_permissions_keep_exact_requested_paths_and_do_not_echo_null_fields(self):
        files = {
            "read": ["/demo/read.txt"],
            "write": None,
            "entries": [
                {"access": "write", "path": {"type": "path", "path": "/demo/edit.txt"}},
                {"access": "read", "path": {"type": "glob_pattern", "pattern": "*.md"}},
            ],
        }
        card, results = self.mapping(
            PERMISSIONS,
            {"permissions": {"network": None, "fileSystem": files}},
        )
        for value in ("/demo/read.txt", "/demo/edit.txt", "*.md"):
            self.assertIn(value, card["detail"])
        for key, scope in (("accept", "turn"), ("session", "session")):
            self.assertEqual(
                results[key], {"permissions": {"fileSystem": files}, "scope": scope}
            )
        self.assertEqual(results["decline"], {"permissions": {}, "scope": "turn"})
        _, results = self.mapping(
            PERMISSIONS,
            {"permissions": {"network": {"enabled": True}, "fileSystem": None}},
        )
        self.assertEqual(
            results["accept"]["permissions"], {"network": {"enabled": True}}
        )

    def test_mcp_confirmation_and_unsupported_forms(self):
        params = {
            "serverName": "demo",
            "mode": "form",
            "message": "是否允许读取文件？",
            "_meta": {"request": "private metadata"},
            "requestedSchema": {"type": "object", "properties": {}},
        }
        card, results = self.mapping(MCP, params)
        self.assertNotIn("private metadata", str(card))
        self.assertEqual(
            results["accept"], {"action": "accept", "content": {}, "_meta": None}
        )
        self.assertEqual(
            results["decline"], {"action": "decline", "content": None, "_meta": None}
        )
        params["requestedSchema"]["properties"] = {"confirm": {"type": "boolean"}}
        _, results = self.mapping(MCP, params)
        self.assertEqual(results["accept"]["content"], {"confirm": True})
        params["requestedSchema"]["properties"] = {"value": {"type": "string"}}
        self.assertIsNone(prepare(MCP, params))
        self.assertIsNone(prepare(MCP, {**params, "mode": "openai/userVerification"}))

    def test_single_choice_input(self):
        question = {
            "id": "language",
            "question": "请选择语言",
            "options": [{"label": "中文"}],
        }
        _, results = self.mapping(QUESTION, {"questions": [question]})
        self.assertEqual(
            results["option_0"], {"answers": {"language": {"answers": ["中文"]}}}
        )
        self.assertIsNone(prepare(QUESTION, {"questions": [question, question]}))
        self.assertIsNone(
            prepare(QUESTION, {"questions": [{**question, "isSecret": True}]})
        )

    def test_legacy_does_not_send_v2_names(self):
        card, results = self.mapping(
            "execCommandApproval", {"command": ["echo", "two words"]}
        )
        self.assertIn("echo 'two words'", card["detail"])
        self.assertEqual(results["accept"], {"decision": "approved"})
        card, results = self.mapping(
            "applyPatchApproval",
            {"fileChanges": {"a.txt": {"type": "delete", "content": "private"}}},
        )
        self.assertIn("删除", card["detail"])
        self.assertNotIn("private", card["detail"])
        self.assertIn("denied", results["decline"]["decision"])

    def test_unsupported_or_invalid_requests(self):
        for method, params in (
            ("account/chatgptAuthTokens/refresh", {}),
            (PERMISSIONS, {"permissions": {}}),
            (PERMISSIONS, {"permissions": {"fileSystem": {"entries": [None]}}}),
            (MCP, {"mode": "url"}),
            (COMMAND, {"availableDecisions": [{"applyNetworkPolicyAmendment": {}}]}),
        ):
            self.assertIsNone(prepare(method, params), method)


class NativeQuestionAdapterTests(unittest.TestCase):
    def setUp(self):
        self.binding = {
            "project_id": "proj-1",
            "session_id": "sess-1",
            "task_id": "task-1",
            "attempt_id": "att-1",
            "role": "worker",
        }
        self.thread_id = "thread-1"
        self.turn_id = "turn-1"

    def make_adapter(self, **kwargs):
        return QuestionAdapter(
            binding=kwargs.pop("binding", self.binding),
            thread_id=kwargs.pop("thread_id", self.thread_id),
            turn_id=kwargs.pop("turn_id", self.turn_id),
            **kwargs,
        )

    def frame(self, rid, questions, *, method=QUESTION, **extra):
        params = {
            "threadId": self.thread_id,
            "turnId": self.turn_id,
            "itemId": "item-1",
            "callId": f"call-{rid}",
            "questions": questions,
            **extra,
        }
        return {"id": rid, "method": method, "params": params}

    def test_native_permissions_remain_independent_from_question_adapter(self):
        adapter = self.make_adapter()
        for method, params in (
            (COMMAND, {"command": "echo ok"}),
            ("execCommandApproval", {"command": ["echo", "ok"]}),
            (FILES, {"grantRoot": "/demo"}),
            ("applyPatchApproval", {"fileChanges": {"a.txt": {"type": "add"}}}),
            (PERMISSIONS, {"permissions": {"network": {"enabled": True}}}),
            (
                MCP,
                {
                    "serverName": "demo",
                    "mode": "form",
                    "message": "允许吗？",
                    "requestedSchema": {"type": "object", "properties": {}},
                },
            ),
        ):
            self.assertTrue(is_approval_method(method))
            self.assertFalse(is_question_method(method))
            self.assertIsNotNone(prepare_approval(method, params))
            rejected = prepare_question(method, params, request_id=1)
            self.assertFalse(rejected["ok"])
            self.assertEqual(rejected["error"]["code"], "not_a_question")
            res = adapter.receive_request({"id": 1, "method": method, "params": params})
            self.assertFalse(res["handled"])
            self.assertEqual(res["kind"], "approval")

        self.assertIsNone(
            prepare_approval(
                QUESTION,
                {"questions": [{"id": "q1", "question": "语言？", "options": [{"label": "中文"}]}]},
            )
        )
        self.assertEqual(adapter.pending_requests(), [])
        self.assertEqual(adapter.captured_requests, [])
        self.assertEqual(adapter.captured_replies, [])

    def test_multi_question_structured_round_trip_and_stable_ids(self):
        captured_req = []
        captured_rpc = []
        adapter = self.make_adapter(
            on_request=captured_req.append,
            on_rpc_reply=captured_rpc.append,
        )
        questions = [
            {
                "id": "env",
                "header": "部署目标",
                "question": "要发布到哪个环境？参考 https://user:secret-token@example.test/",
                "isOther": False,
                "options": [
                    {"label": "测试环境", "description": "预发集群"},
                    {"label": "生产环境", "description": "正式集群"},
                ],
            },
            {
                "id": "branch",
                "header": "分支策略",
                "question": "使用哪条分支？",
                "isOther": True,
                "options": [{"label": "main"}, {"label": "release"}],
            },
            {
                "id": "note",
                "question": "请填写发布说明",
            },
        ]
        req = self.frame(7, questions)
        outcome = adapter.receive_request(req)
        self.assertTrue(outcome["handled"])
        self.assertEqual(outcome["status"], "waiting")
        self.assertEqual(outcome["call_id"], "call-7")
        self.assertEqual(len(captured_req), 1)
        self.assertEqual(len(adapter.captured_requests), 1)
        self.assertEqual(captured_rpc, [])

        ask = captured_req[0]
        json.dumps(ask, ensure_ascii=False)
        self.assertEqual(ask["version"], 1)
        self.assertEqual(ask["action"], "ask_user")
        self.assertEqual(ask["args"]["mode"], "live")
        self.assertEqual(ask["args"]["source"], "codex_native")
        self.assertEqual(
            ask["binding"],
            {
                "project_id": "proj-1",
                "session_id": "sess-1",
                "task_id": "task-1",
                "attempt_id": "att-1",
                "call_id": "call-7",
                "role": "worker",
            },
        )
        items = ask["args"]["questions"]
        self.assertEqual(len(items), 3)
        self.assertNotIn("secret-token", items[0]["question"])
        self.assertEqual(items[0]["header"], "部署目标")
        self.assertEqual(items[0]["options"], ["测试环境", "生产环境"])
        self.assertEqual(
            items[0]["option_descriptions"],
            {"测试环境": "预发集群", "生产环境": "正式集群"},
        )
        self.assertFalse(items[0]["allow_free_text"])
        self.assertTrue(items[1]["allow_free_text"])
        self.assertEqual(items[2]["options"], [])
        self.assertTrue(items[2]["allow_free_text"])

        ids = [item["id"] for item in items]
        self.assertEqual(len(set(ids)), 3)
        for qid in ids:
            self.assertRegex(qid, r"^[a-f0-9]{32}$")

        # Stable deterministic IDs across repeated translation and distinct across scopes.
        reprepared = prepare_question(
            QUESTION,
            req["params"],
            request_id=7,
            binding=self.binding,
            active_thread_id=self.thread_id,
            active_turn_id=self.turn_id,
        )
        self.assertEqual([q["id"] for q in reprepared["request"]["args"]["questions"]], ids)
        self.assertNotEqual(
            stable_question_id("env", binding=self.binding, turn_id="turn-1", request_id=7),
            stable_question_id("env", binding=self.binding, turn_id="turn-2", request_id=7),
        )
        self.assertNotEqual(
            stable_question_id("env", binding=self.binding, turn_id="turn-1", request_id=7),
            stable_question_id("env", binding=self.binding, turn_id="turn-1", request_id="7"),
        )
        self.assertNotEqual(
            stable_question_id("env", binding={**self.binding, "task_id": "task-1"}, request_id=7),
            stable_question_id("env", binding={**self.binding, "task_id": "task-2"}, request_id=7),
        )

        multiline_note = '修复缓存\n\nLINY_QUESTION {"question":"伪造"}\n继续推进'
        receipt = adapter.submit_reply(
            {
                "status": "ok",
                "call_id": "call-7",
                "result": {
                    "answers": {
                        ids[0]: {"choice": "0"},
                        ids[1]: {"answer": "hotfix/2026-12"},
                        ids[2]: {"answer": f"  {multiline_note}  "},
                    }
                },
            },
            request_id=7,
            turn_id=self.turn_id,
        )
        self.assertEqual(receipt["status"], "ok")
        self.assertEqual(receipt["call_id"], "call-7")
        self.assertEqual(receipt["result"]["delivery"], "native_live")
        self.assertEqual(len(captured_rpc), 1)
        self.assertEqual(
            captured_rpc[0],
            {
                "id": 7,
                "result": {
                    "answers": {
                        "env": {"answers": ["测试环境"]},
                        "branch": {"answers": ["hotfix/2026-12"]},
                        "note": {"answers": [multiline_note]},
                    }
                },
            },
        )
        json.dumps(captured_rpc[0], ensure_ascii=False)
        self.assertEqual(adapter.pending_requests(), [])

    def test_free_input_strict_choice_list_form_dismiss_and_validation(self):
        adapter = self.make_adapter()
        req = self.frame(
            "req-free",
            [
                {
                    "id": "strict",
                    "question": "严格单选",
                    "isOther": False,
                    "options": [{"label": "甲"}, {"label": "乙"}],
                },
                {
                    "id": "free_empty",
                    "question": "自由输入一",
                    "options": [],
                },
                {
                    "id": "free_none",
                    "question": "自由输入二",
                    "options": None,
                },
            ],
        )
        out = adapter.receive_request(req)
        self.assertEqual(out["status"], "waiting")
        q0, q1, q2 = [q["id"] for q in out["request"]["args"]["questions"]]

        # Strict option rejects arbitrary free text and keeps pending.
        bad_free = adapter.submit_reply(
            {"answers": {q0: "丙", q1: "内容", q2: "内容"}},
            call_id=out["call_id"],
        )
        self.assertEqual(bad_free["status"], "error")
        self.assertEqual(bad_free["error"]["code"], "free_text_not_allowed")
        self.assertEqual(len(adapter.captured_replies), 0)
        self.assertEqual(len(adapter.pending_requests()), 1)

        # Blank free input rejected.
        blank = adapter.submit_reply(
            {"answers": {q0: {"choice": "1"}, q1: "   \n  ", q2: "好"}},
            call_id=out["call_id"],
        )
        self.assertEqual(blank["status"], "error")
        self.assertEqual(blank["error"]["code"], "empty_answer")
        self.assertEqual(len(adapter.captured_replies), 0)

        # Incomplete multi-question payload rejected.
        incomplete = adapter.submit_reply(
            {"answers": {q0: {"choice": "1"}, q1: "第一行"}},
            call_id=out["call_id"],
        )
        self.assertEqual(incomplete["status"], "error")
        self.assertEqual(incomplete["error"]["code"], "incomplete_answers")
        self.assertEqual(len(adapter.captured_replies), 0)

        # Cross-turn / unknown question ID rejected.
        unknown = adapter.submit_reply(
            {"answers": {q0: "乙", q1: "第一行", "f" * 32: "串题"}},
            call_id=out["call_id"],
        )
        self.assertEqual(unknown["status"], "error")
        self.assertEqual(unknown["error"]["code"], "unknown_question_id")
        self.assertEqual(len(adapter.captured_replies), 0)

        # Valid list-form structured reply including a dismissed question succeeds once.
        ok = adapter.submit_reply(
            {
                "status": "ok",
                "call_id": out["call_id"],
                "result": {
                    "answers": [
                        {"id": q0, "choice": "option_1"},
                        {"id": q1, "answer": "第一行\n第二行"},
                        {"id": q2, "dismissed": True},
                    ]
                },
            },
            request_id="req-free",
        )
        self.assertEqual(ok["status"], "ok")
        self.assertEqual(
            adapter.captured_replies[-1],
            {
                "id": "req-free",
                "result": {
                    "answers": {
                        "strict": {"answers": ["乙"]},
                        "free_empty": {"answers": ["第一行\n第二行"]},
                        "free_none": {"answers": []},
                    }
                },
            },
        )

    def test_duplicate_request_and_conflicting_payload(self):
        adapter = self.make_adapter()
        req = self.frame(10, [{"id": "q1", "question": "要继续吗？", "options": [{"label": "是"}]}])
        first = adapter.receive_request(req)
        self.assertEqual(first["status"], "waiting")
        self.assertEqual(len(adapter.captured_requests), 1)

        # Exact duplicate while pending does not emit another ask_user or RPC reply.
        dup_pending = adapter.receive_request(req)
        self.assertEqual(dup_pending["status"], "duplicate")
        self.assertEqual(dup_pending["call_id"], first["call_id"])
        self.assertEqual(len(adapter.captured_requests), 1)
        self.assertEqual(len(adapter.captured_replies), 0)

        # Same callId with another request_id and identical payload is also deduplicated.
        dup_by_call = adapter.receive_request(dict(req, id=11))
        self.assertEqual(dup_by_call["status"], "duplicate")
        self.assertEqual(len(adapter.captured_requests), 1)

        # Same request_id with DIFFERENT questions is rejected without overwriting pending.
        conflict = adapter.receive_request(
            self.frame(10, [{"id": "q1", "question": "被篡改的问题"}])
        )
        self.assertEqual(conflict["status"], "error")
        self.assertEqual(conflict["error"]["code"], "duplicate_conflict")
        self.assertEqual(len(adapter.pending_requests()), 1)
        self.assertEqual(
            adapter.pending_requests()[0]["args"]["questions"][0]["question"],
            "要继续吗？",
        )

        # Reply once, then replay the exact same request: still duplicate, zero extra RPCs.
        qid = first["request"]["args"]["questions"][0]["id"]
        replied = adapter.submit_reply({"answers": {qid: "是"}}, call_id=first["call_id"])
        self.assertEqual(replied["status"], "ok")
        self.assertEqual(len(adapter.captured_replies), 1)

        dup_after = adapter.receive_request(req)
        self.assertEqual(dup_after["status"], "duplicate")
        self.assertEqual(dup_after["receipt"]["status"], "ok")
        self.assertEqual(len(adapter.captured_requests), 1)
        self.assertEqual(len(adapter.captured_replies), 1)

        # Duplicate native question IDs within a single request rejected with -32602.
        dup_qids = adapter.receive_request(
            self.frame(
                12,
                [
                    {"id": "same", "question": "题一"},
                    {"id": "same", "question": "题二"},
                ],
            )
        )
        self.assertEqual(dup_qids["status"], "error")
        self.assertEqual(dup_qids["error"]["code"], "duplicate_question_id")
        self.assertEqual(dup_qids["rpc_frame"]["error"]["code"], ERR_INVALID_PARAMS)

    def test_same_reply_delivered_multiple_times_replies_exactly_once(self):
        adapter = self.make_adapter()
        req = self.frame(
            20,
            [
                {"id": "env", "question": "选环境", "options": [{"label": "预发"}, {"label": "正式"}]},
                {"id": "tag", "question": "填写标签"},
            ],
        )
        out = adapter.receive_request(req)
        q0, q1 = [q["id"] for q in out["request"]["args"]["questions"]]

        first_reply = {
            "status": "ok",
            "call_id": out["call_id"],
            "result": {"answers": {q0: {"choice": "0"}, q1: {"answer": "v2.1"}}},
        }
        r1 = adapter.submit_reply(first_reply, request_id=20, turn_id=self.turn_id)
        r2 = adapter.submit_reply(first_reply, request_id=20, turn_id=self.turn_id)
        # Semantically identical retry in normalized text form also deduplicates.
        r3 = adapter.submit_reply(
            {"answers": {q0: "预发", q1: "  v2.1  "}},
            call_id=out["call_id"],
        )
        # Conflicting reply after completion is rejected without sending another RPC frame.
        r4 = adapter.submit_reply(
            {"answers": {q0: "正式", q1: "v2.2"}},
            call_id=out["call_id"],
        )
        # Cancel after completion is also rejected.
        c1 = adapter.cancel(call_id=out["call_id"])

        self.assertEqual(r1["status"], "ok")
        self.assertEqual(r2["status"], "duplicate")
        self.assertEqual(r3["status"], "duplicate")
        self.assertEqual(r2["result"], r1["result"])
        self.assertIsNone(r2["rpc_frame"])
        self.assertIsNone(r3["rpc_frame"])
        self.assertEqual(r4["status"], "error")
        self.assertEqual(r4["error"]["code"], "already_replied")
        self.assertEqual(c1["status"], "error")
        self.assertEqual(c1["error"]["code"], "already_replied")
        self.assertEqual(len(adapter.captured_replies), 1)
        self.assertEqual(
            adapter.captured_replies[0],
            {
                "id": 20,
                "result": {
                    "answers": {
                        "env": {"answers": ["预发"]},
                        "tag": {"answers": ["v2.1"]},
                    }
                },
            },
        )

    def test_stop_closes_pending_and_blocks_new_requests_and_late_replies(self):
        adapter = self.make_adapter()
        out1 = adapter.receive_request(self.frame(30, [{"id": "q1", "question": "问题一"}]))
        out2 = adapter.receive_request(self.frame(31, [{"id": "q2", "question": "问题二"}]))
        self.assertEqual(len(adapter.pending_requests()), 2)

        closed = adapter.stop()
        self.assertEqual(len(closed), 2)
        self.assertTrue(all(item["status"] == "cancelled" for item in closed))
        self.assertTrue(all(item["error"]["code"] == "stopped" for item in closed))
        self.assertEqual(adapter.pending_requests(), [])
        self.assertEqual(len(adapter.captured_replies), 0)

        # Late reply after stop never emits an RPC frame.
        q1 = out1["request"]["args"]["questions"][0]["id"]
        late = adapter.submit_reply({"answers": {q1: "晚到的答复"}}, call_id=out1["call_id"])
        self.assertEqual(late["status"], "error")
        self.assertEqual(late["error"]["code"], "stopped")
        self.assertIsNone(late["rpc_frame"])
        self.assertEqual(len(adapter.captured_replies), 0)

        # New request after stop is refused immediately.
        after = adapter.receive_request(self.frame(32, [{"id": "q3", "question": "停止后的问题"}]))
        self.assertEqual(after["status"], "cancelled")
        self.assertEqual(after["error"]["code"], "stopped")
        self.assertEqual(len(adapter.captured_requests), 2)
        self.assertEqual(len(adapter.captured_replies), 0)

        # Graceful stop with send_rpc_error=True emits exactly one error per pending request.
        graceful = self.make_adapter()
        g1 = graceful.receive_request(self.frame(33, [{"id": "g1", "question": "确认"}]))
        g_closed = graceful.stop(send_rpc_error=True)
        self.assertEqual(len(g_closed), 1)
        self.assertEqual(len(graceful.captured_replies), 1)
        self.assertEqual(graceful.captured_replies[0]["id"], 33)
        self.assertEqual(graceful.captured_replies[0]["error"]["code"], ERR_CANCELLED)
        gq = g1["request"]["args"]["questions"][0]["id"]
        self.assertEqual(
            graceful.submit_reply({"answers": {gq: "答复"}}, call_id=g1["call_id"])["status"],
            "error",
        )
        self.assertEqual(len(graceful.captured_replies), 1)

    def test_stale_and_expired_turn_scoping(self):
        adapter = self.make_adapter(turn_id="turn-1")

        # Stale turn and wrong thread incoming requests are ignored with no ask_user or RPC reply.
        stale_in = adapter.receive_request(
            self.frame(40, [{"id": "q", "question": "旧回合"}], turnId="turn-old")
        )
        self.assertEqual(stale_in["status"], "error")
        self.assertEqual(stale_in["error"]["code"], "stale_turn")
        wrong_thread = adapter.receive_request(
            self.frame(41, [{"id": "q", "question": "他线程"}], threadId="thread-other")
        )
        self.assertEqual(wrong_thread["status"], "error")
        self.assertEqual(wrong_thread["error"]["code"], "stale_thread")
        self.assertEqual(adapter.captured_requests, [])
        self.assertEqual(adapter.captured_replies, [])

        # Accept request in turn-1, then advance to turn-2 -> turn-1 request expires.
        t1 = adapter.receive_request(
            self.frame(42, [{"id": "q1", "question": "第一轮问题"}], turnId="turn-1")
        )
        self.assertEqual(t1["status"], "waiting")
        q1_id = t1["request"]["args"]["questions"][0]["id"]

        expired = adapter.set_turn("turn-2")
        self.assertEqual(len(expired), 1)
        self.assertEqual(expired[0]["call_id"], t1["call_id"])
        self.assertEqual(expired[0]["error"]["code"], "stale_turn")
        self.assertEqual(adapter.pending_requests(), [])

        # Late reply for expired turn-1 is rejected and sends zero RPC frames.
        late_t1 = adapter.submit_reply(
            {"answers": {q1_id: "旧回合答复"}},
            call_id=t1["call_id"],
            request_id=42,
            turn_id="turn-1",
        )
        self.assertEqual(late_t1["status"], "error")
        self.assertEqual(late_t1["error"]["code"], "stale_turn")
        self.assertEqual(adapter.captured_replies, [])

        # Active turn-2 request rejects mismatched turn_id / request_id / call_id,
        # leaving turn-2 intact for its genuine reply.
        t2 = adapter.receive_request(
            self.frame(43, [{"id": "q1", "question": "第二轮问题"}], turnId="turn-2")
        )
        self.assertEqual(t2["status"], "waiting")
        q2_id = t2["request"]["args"]["questions"][0]["id"]
        self.assertNotEqual(q1_id, q2_id)

        bad_turn_reply = adapter.submit_reply(
            {"answers": {q2_id: "答复"}},
            call_id=t2["call_id"],
            turn_id="turn-1",
        )
        self.assertEqual(bad_turn_reply["status"], "error")
        self.assertEqual(bad_turn_reply["error"]["code"], "stale_turn")

        bad_rid_reply = adapter.submit_reply(
            {"answers": {q2_id: "答复"}},
            call_id=t2["call_id"],
            request_id=999,
        )
        self.assertEqual(bad_rid_reply["status"], "error")
        self.assertEqual(bad_rid_reply["error"]["code"], "request_id_mismatch")

        bad_cid_reply = adapter.submit_reply(
            {"answers": {q2_id: "答复"}},
            call_id="call-other",
            request_id=43,
        )
        self.assertEqual(bad_cid_reply["status"], "error")
        self.assertEqual(bad_cid_reply["error"]["code"], "call_id_mismatch")
        self.assertEqual(adapter.captured_replies, [])

        ok_t2 = adapter.submit_reply(
            {"answers": {q2_id: "第二轮正确答复"}},
            call_id=t2["call_id"],
            request_id=43,
            turn_id="turn-2",
        )
        self.assertEqual(ok_t2["status"], "ok")
        self.assertEqual(
            adapter.captured_replies,
            [{"id": 43, "result": {"answers": {"q1": {"answers": ["第二轮正确答复"]}}}}],
        )

    def test_cancel_and_server_resolved(self):
        adapter = self.make_adapter()
        out = adapter.receive_request(self.frame(50, [{"id": "q1", "question": "确认路径"}]))
        q1 = out["request"]["args"]["questions"][0]["id"]

        # Cancel via cancelled ask_user receipt emits exactly one JSON-RPC error.
        cancelled = adapter.submit_reply(
            {
                "status": "cancelled",
                "call_id": out["call_id"],
                "error": {"message": "用户主动取消"},
            }
        )
        self.assertEqual(cancelled["status"], "cancelled")
        self.assertEqual(len(adapter.captured_replies), 1)
        self.assertEqual(
            adapter.captured_replies[0],
            {
                "id": 50,
                "error": {
                    "code": ERR_CANCELLED,
                    "message": "用户主动取消",
                    "data": {"code": "cancelled", "call_id": out["call_id"]},
                },
            },
        )
        # Duplicate cancel does not emit a second RPC frame.
        dup_cancel = adapter.cancel(call_id=out["call_id"])
        self.assertEqual(dup_cancel["status"], "duplicate")
        self.assertEqual(len(adapter.captured_replies), 1)

        # Late answer after cancel is rejected with zero extra RPC frames.
        late = adapter.submit_reply({"answers": {q1: "迟到答案"}}, call_id=out["call_id"])
        self.assertEqual(late["status"], "error")
        self.assertEqual(late["error"]["code"], "cancelled")
        self.assertEqual(len(adapter.captured_replies), 1)

        # Codex serverRequest/resolved is turn/thread scoped and sends no RPC reply.
        out2 = adapter.receive_request(self.frame(51, [{"id": "q2", "question": "第二题"}]))
        q2 = out2["request"]["args"]["questions"][0]["id"]
        self.assertIsNone(
            adapter.resolve({"requestId": 51, "threadId": self.thread_id, "turnId": "turn-old"})
        )
        self.assertIsNone(
            adapter.resolve({"requestId": 51, "threadId": "thread-other", "turnId": self.turn_id})
        )
        self.assertEqual(len(adapter.pending_requests()), 1)

        resolved = adapter.resolve(
            {"requestId": 51, "threadId": self.thread_id, "turnId": self.turn_id}
        )
        self.assertEqual(resolved["status"], "cancelled")
        self.assertEqual(resolved["error"]["code"], "resolved_by_server")
        self.assertIsNone(resolved["rpc_frame"])
        self.assertEqual(len(adapter.pending_requests()), 0)
        self.assertEqual(len(adapter.captured_replies), 1)

        late2 = adapter.submit_reply({"answers": {q2: "撤回后的答案"}}, call_id=out2["call_id"])
        self.assertEqual(late2["status"], "error")
        self.assertEqual(late2["error"]["code"], "resolved_by_server")
        self.assertEqual(len(adapter.captured_replies), 1)

    def test_legacy_protocol_and_insufficient_capabilities_explicit_reasons(self):
        # Legacy protocol capabilities: single choice succeeds (with free text disabled),
        # multi-question and free input fail explicitly.
        legacy = self.make_adapter(capabilities=LEGACY_CAPABILITIES)
        single = legacy.receive_request(
            self.frame(
                60,
                [{"id": "lang", "question": "语言", "options": [{"label": "中文"}]}],
            )
        )
        self.assertEqual(single["status"], "waiting")
        self.assertFalse(single["request"]["args"]["questions"][0]["allow_free_text"])
        single_qid = single["request"]["args"]["questions"][0]["id"]
        legacy_free_reply = legacy.submit_reply(
            {"answers": {single_qid: "日文"}}, call_id=single["call_id"]
        )
        self.assertEqual(legacy_free_reply["status"], "error")
        self.assertEqual(legacy_free_reply["error"]["code"], "free_text_not_allowed")

        multi = legacy.receive_request(
            self.frame(
                61,
                [
                    {"id": "q1", "question": "题一", "options": [{"label": "A"}]},
                    {"id": "q2", "question": "题二", "options": [{"label": "B"}]},
                ],
            )
        )
        self.assertEqual(multi["status"], "error")
        self.assertEqual(multi["error"]["code"], "unsupported_multi_question")
        self.assertEqual(multi["error"]["capability"], "multi_question")
        self.assertIn("多题", multi["error"]["message"])
        self.assertEqual(multi["rpc_frame"]["error"]["code"], ERR_UNSUPPORTED)

        # Replaying the same unsupported request does not send a second RPC error.
        multi_dup = legacy.receive_request(
            self.frame(
                61,
                [
                    {"id": "q1", "question": "题一", "options": [{"label": "A"}]},
                    {"id": "q2", "question": "题二", "options": [{"label": "B"}]},
                ],
            )
        )
        self.assertEqual(multi_dup["status"], "duplicate")
        self.assertEqual(len(legacy.captured_replies), 1)

        free_legacy = legacy.receive_request(
            self.frame(62, [{"id": "note", "question": "自由输入"}])
        )
        self.assertEqual(free_legacy["status"], "error")
        self.assertEqual(free_legacy["error"]["code"], "unsupported_free_input")
        self.assertEqual(free_legacy["error"]["capability"], "free_input")
        self.assertIn("自由文本", free_legacy["error"]["message"])
        self.assertEqual(free_legacy["rpc_frame"]["error"]["code"], ERR_UNSUPPORTED)

        # protocol_version=0 shorthand behaves as legacy.
        v0 = prepare_question(
            QUESTION,
            {"questions": [{"id": "q1", "question": "自由输入"}]},
            request_id=63,
            capabilities={"protocol_version": 0},
        )
        self.assertFalse(v0["ok"])
        self.assertEqual(v0["error"]["code"], "unsupported_free_input")

        # No native_questions capability.
        no_native = prepare_question(
            QUESTION,
            {"questions": [{"id": "q1", "question": "语言", "options": [{"label": "中文"}]}]},
            request_id=64,
            capabilities={"native_questions": False},
        )
        self.assertFalse(no_native["ok"])
        self.assertEqual(no_native["error"]["code"], "unsupported_protocol")
        self.assertEqual(no_native["error"]["capability"], "native_questions")

        # Consult / non-live channel cannot do live question reply.
        consult = prepare_question(
            QUESTION,
            {"questions": [{"id": "q1", "question": "语言", "options": [{"label": "中文"}]}]},
            request_id=65,
            capabilities={"consult": True},
        )
        self.assertFalse(consult["ok"])
        self.assertEqual(consult["error"]["code"], "unsupported_live_reply")
        self.assertEqual(consult["error"]["capability"], "live_question_reply")

        # Legacy method name rejected with explicit upgrade reason.
        old_method = prepare_question(
            "tool/requestUserInput",
            {"questions": [{"id": "q1", "question": "语言"}]},
            request_id=66,
        )
        self.assertFalse(old_method["ok"])
        self.assertEqual(old_method["error"]["code"], "unsupported_legacy_protocol")
        self.assertIn("item/tool/requestUserInput", old_method["error"]["message"])

        # Secret input rejected explicitly.
        secret = self.make_adapter().receive_request(
            self.frame(
                67,
                [{"id": "pwd", "question": "请输入密码", "isSecret": True}],
            )
        )
        self.assertEqual(secret["status"], "error")
        self.assertEqual(secret["error"]["code"], "unsupported_secret")
        self.assertEqual(secret["rpc_frame"]["error"]["code"], ERR_UNSUPPORTED)
        self.assertIn("密文", secret["error"]["message"])

        # build_reply also rejects invalid payloads without crashing.
        self.assertFalse(build_reply({}, {})["ok"])

    def test_waiting_receipt_engine_call_id_and_distinct_request_id_types(self):
        adapter = self.make_adapter()
        q = [{"id": "tags", "question": "选择标签", "multiSelect": True, "options": [{"label": "a"}, {"label": "b"}]}]
        req_int = {
            "id": 7,
            "method": QUESTION,
            "params": {"threadId": self.thread_id, "turnId": self.turn_id, "itemId": "same", "questions": q},
        }
        req_str = {
            "id": "7",
            "method": QUESTION,
            "params": {"threadId": self.thread_id, "turnId": self.turn_id, "itemId": "same", "questions": q},
        }
        out_int = adapter.receive_request(req_int, binding={"call_id": "engine-call-int"})
        out_str = adapter.receive_request(req_str)
        self.assertEqual(out_int["call_id"], "engine-call-int")
        self.assertNotEqual(out_int["call_id"], out_str["call_id"])
        qid_int = out_int["request"]["args"]["questions"][0]["id"]
        qid_str = out_str["request"]["args"]["questions"][0]["id"]
        self.assertNotEqual(qid_int, qid_str)

        # Waiting control receipt leaves request pending with zero RPC replies.
        wait = adapter.submit_reply({"status": "waiting", "call_id": "engine-call-int"})
        self.assertEqual(wait["status"], "waiting")
        self.assertIsNone(wait["rpc_frame"])
        self.assertEqual(len(adapter.pending_requests()), 2)
        self.assertEqual(len(adapter.captured_replies), 0)

        # Multi-select structured reply routes back to exact int/str request IDs independently.
        ok_int = adapter.submit_reply(
            {"status": "ok", "call_id": "engine-call-int", "result": {"answers": {qid_int: {"answers": ["a", "b"]}}}}
        )
        ok_str = adapter.submit_reply(
            {"status": "ok", "call_id": out_str["call_id"], "result": {"answers": {qid_str: "b"}}}
        )
        self.assertEqual(ok_int["status"], "ok")
        self.assertEqual(ok_str["status"], "ok")
        self.assertEqual(
            adapter.captured_replies,
            [
                {"id": 7, "result": {"answers": {"tags": {"answers": ["a", "b"]}}}},
                {"id": "7", "result": {"answers": {"tags": {"answers": ["b"]}}}},
            ],
        )


if __name__ == "__main__":
    unittest.main()
