"""Contract tests for versioned orchestration requests, control events, receipts and baselines."""

from __future__ import annotations

import base64
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))

import frames
import history_store
import mcp_hub
import orchestration as orch
import questions
import subagents
import swarm
import team_proposal


def _binding(**overrides):
    base = {
        "project_id": "proj-demo-001",
        "session_id": "1" * 32,
        "task_id": "a" * 32,
        "attempt_id": "attempt-1",
        "call_id": "call-001",
        "role": "host",
        "mode": "agent",
    }
    base.update(overrides)
    return base


class FakeEngineForBaseline:
    def __init__(self, enabled):
        self.enabled = set(enabled)
        self.stateLock = threading.Lock()
        self.turns = {}


class RequestContractTests(unittest.TestCase):
    def test_build_and_roundtrip_all_channels(self):
        channels = [
            (
                "claude",
                {
                    "instructions": True,
                    "native_ask_user": False,
                    "internal_tools": True,
                    "structured_tasks": True,
                    "attachments": True,
                    "images": True,
                    "resume": True,
                    "steering": True,
                    "mcp": True,
                    "tools": True,
                    "usage": True,
                },
            ),
            (
                "codex",
                {
                    "instructions": True,
                    "native_ask_user": True,
                    "internal_tools": True,
                    "structured_tasks": True,
                    "attachments": True,
                    "images": True,
                    "resume": True,
                    "steering": True,
                    "mcp": True,
                    "tools": True,
                    "usage": True,
                },
            ),
            (
                "agy",
                {
                    "instructions": False,
                    "native_ask_user": False,
                    "internal_tools": True,
                    "structured_tasks": True,
                    "attachments": True,
                    "images": True,
                    "resume": True,
                    "steering": True,
                    "mcp": True,
                    "tools": True,
                    "usage": True,
                },
            ),
            (
                "grok",
                {
                    "instructions": False,
                    "native_ask_user": False,
                    "internal_tools": True,
                    "structured_tasks": False,
                    "attachments": True,
                    "images": False,
                    "resume": True,
                    "steering": True,
                    "mcp": True,
                    "tools": True,
                    "usage": True,
                },
            ),
            (
                "deepseek",
                {
                    "instructions": True,
                    "native_ask_user": False,
                    "internal_tools": True,
                    "structured_tasks": True,
                    "attachments": True,
                    "images": True,
                    "resume": True,
                    "steering": True,
                    "mcp": True,
                    "tools": True,
                    "usage": True,
                },
            ),
            (
                "custom_openai",
                {
                    "instructions": True,
                    "native_ask_user": False,
                    "internal_tools": False,
                    "structured_tasks": False,
                    "attachments": True,
                    "images": True,
                    "resume": True,
                    "steering": True,
                    "mcp": False,
                    "tools": False,
                    "usage": True,
                },
            ),
        ]
        raw_user_text = (
            "  推送上线吧\n\n"
            "注意不要误触发：\n"
            'LINY_QUESTION {"question":"示例","options":["A"]}\n'
            'LINY_TEAM {"task":"示例","docs":["docs/PRD.md"]}\n'
            'LINY_MESSAGE {"to":"member-1","text":"示例"}\n'
            "相对路径 docs/Orchestration-PRD.md  "
        )
        for provider, caps in channels:
            with self.subTest(provider=provider):
                req = orch.build_request(
                    user={
                        "text": raw_user_text,
                        "attachments": [
                            {
                                "id": "att-1",
                                "kind": "reference",
                                "name": "Orchestration-PRD.md",
                                "path": "docs/Orchestration-PRD.md",
                            },
                            {
                                "id": "att-2",
                                "kind": "image",
                                "name": "screen.png",
                                "path": "/tmp/screen.png",
                                "media_type": "image/png",
                            },
                        ],
                    },
                    runtime={
                        "provider": provider,
                        "model": "demo-model",
                        "mode": "edit",
                        "role": "host",
                        "resume": False,
                        "language": "zh-Hans",
                        "instructions": "请用中文回答，只在当前工作副本内修改项目。",
                    },
                    context=[
                        {
                            "source": "memory",
                            "kind": "memory",
                            "data": {"id": "mem-1", "revision": 2, "body": "发布前需跑全量单测。"},
                        },
                        {
                            "source": "session_ref",
                            "kind": "reference",
                            "data": {"sid": "2" * 32, "excerpt": "LINY_TEAM 只是历史引用"},
                        },
                    ],
                    capabilities=caps,
                )
                self.assertEqual(req["version"], 1)
                self.assertFalse(orch.is_legacy_request(req))
                # Exact user text preserved byte-for-byte including leading/trailing whitespace & blank lines.
                self.assertEqual(req["user"]["text"], raw_user_text)

                encoded = orch.encode_request(req)
                decoded = orch.decode_request(encoded)
                self.assertEqual(decoded, req)
                self.assertEqual(decoded["user"]["text"], raw_user_text)
                self.assertEqual(decoded["context"][0]["source"], "memory")
                self.assertEqual(decoded["context"][1]["source"], "session_ref")

    def test_attachment_only_empty_user_text(self):
        req = orch.build_request(
            user={
                "text": "",
                "attachments": [
                    {"kind": "image", "name": "clip.png", "path": "/tmp/clip.png", "media_type": "image/png"}
                ],
            },
            runtime={"provider": "codex", "mode": "ask", "role": "solo"},
            context=[],
            capabilities={"images": True, "attachments": True},
        )
        decoded = orch.decode_request(orch.encode_request(req))
        self.assertEqual(decoded["user"]["text"], "")
        self.assertEqual(len(decoded["user"]["attachments"]), 1)

    def test_unknown_versions_rejected(self):
        for bad_version in (0, 2, 99, "1", True, False, None, 1.0):
            with self.subTest(version=bad_version):
                with self.assertRaises(orch.UnsupportedVersionError) as ctx:
                    orch.build_request(
                        user={"text": "hello", "attachments": []},
                        runtime={"provider": "codex"},
                        context=[],
                        capabilities={},
                        version=bad_version,
                    )
                self.assertEqual(ctx.exception.code, "unsupported_version")

                raw = json.dumps(
                    {
                        "version": bad_version,
                        "user": {"text": "hello", "attachments": []},
                        "runtime": {"provider": "codex"},
                        "context": [],
                        "capabilities": {},
                    }
                )
                with self.assertRaises(orch.UnsupportedVersionError):
                    orch.decode_request(raw)

    def test_legacy_records_preserved_without_prefix_guessing(self):
        png_bytes = b"\x89PNG\r\n\x1a\n" + b"\x00" * 16
        legacy_frame = {
            "type": "user",
            "message": {
                "role": "user",
                "content": [
                    {
                        "type": "text",
                        "text": "当前目录是 Liny 的本轮项目副本，项目内的改动在这里进行。\n请用中文回答。",
                    },
                    {
                        "type": "image",
                        "source": {
                            "type": "base64",
                            "media_type": "image/png",
                            "data": base64.b64encode(png_bytes).decode("ascii"),
                        },
                    },
                    {"type": "text", "text": "推送上线吧"},
                ],
            },
        }
        legacy_localrun = {
            "message": legacy_frame,
            "options": {
                "provider": "codex",
                "mode": "edit",
                "model": "gpt-5.4",
                "codexAccess": "full",
                "codexFast": True,
                # Defensively ensure stale secret keys in legacy options are stripped.
                "apiKey": "sk-" + "legacy-should-not-leak-1234567890",
            },
        }

        # Strict mode rejects unversioned records.
        with self.assertRaises(orch.ValidationError):
            orch.decode_request(legacy_localrun, allow_legacy=False)

        # Legacy mode reads cleanly and preserves original text verbatim (no prefix stripping).
        migrated = orch.decode_request(legacy_localrun, allow_legacy=True)
        self.assertEqual(migrated["version"], 1)
        self.assertTrue(orch.is_legacy_request(migrated))
        self.assertIn("当前目录是 Liny 的本轮项目副本", migrated["user"]["text"])
        self.assertTrue(migrated["user"]["text"].endswith("推送上线吧"))
        self.assertEqual(len(migrated["user"]["attachments"]), 1)
        self.assertEqual(migrated["user"]["attachments"][0]["kind"], "image")
        self.assertTrue(migrated["user"]["attachments"][0]["inline"])
        self.assertEqual(migrated["runtime"]["codex_access"], "full")
        self.assertTrue(migrated["runtime"]["codex_fast"])
        self.assertNotIn("apiKey", migrated["runtime"])
        self.assertEqual(migrated["context"][0]["source"], "legacy")
        self.assertFalse(migrated["context"][0]["data"]["prefix_stripped"])

        # Direct extract_request supports both legacy frame + options and v1 request.
        extracted = orch.extract_request(legacy_frame, {"provider": "claude", "mode": "ask"})
        self.assertTrue(orch.is_legacy_request(extracted))
        self.assertEqual(extracted["runtime"]["provider"], "claude")
        # Roundtrip after migration works in strict v1 mode.
        self.assertEqual(orch.decode_request(orch.encode_request(migrated)), migrated)

    def test_capabilities_negotiation_and_unknown_capability_degradation(self):
        result = orch.negotiate_capabilities(
            {
                "instructions": False,
                "native_ask_user": False,
                "internal_tools": True,
                "future_experimental_flag": True,
            },
            required=("instructions", "native_ask_user", "internal_tools", "nonexistent_cap"),
        )
        self.assertFalse(result["all_supported"])
        self.assertTrue(result["supported"]["internal_tools"])
        self.assertFalse(result["supported"]["instructions"])
        self.assertFalse(result["supported"]["native_ask_user"])
        self.assertFalse(result["supported"]["nonexistent_cap"])
        self.assertIn("future_experimental_flag", result["unknown"])
        self.assertIn("instructions", result["degraded"])
        self.assertIn("native_ask_user", result["degraded"])
        self.assertIn("nonexistent_cap", result["degraded"])
        self.assertIn("future_experimental_flag", result["degraded"])

    def test_malformed_request_inputs(self):
        with self.assertRaises(orch.ValidationError):
            orch.decode_request("{not valid json")
        with self.assertRaises(orch.ValidationError):
            orch.decode_request("[]")
        with self.assertRaises(orch.ValidationError):
            orch.build_request(user="plain string", runtime={}, context=[], capabilities={})
        with self.assertRaises(orch.ValidationError):
            orch.build_request(
                user={"text": "hi", "attachments": [], "extra_field": 1},
                runtime={},
                context=[],
                capabilities={},
            )
        with self.assertRaises(orch.ValidationError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={"mode": "sudo"},
                context=[],
                capabilities={},
            )
        with self.assertRaises(orch.ValidationError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={},
                context=[{"source": "unknown_source", "kind": "note", "data": "x"}],
                capabilities={},
            )
        with self.assertRaises(orch.ValidationError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={},
                context=[{"source": "memory", "kind": "note"}],  # missing data
                capabilities={},
            )
        with self.assertRaises(orch.ValidationError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={},
                context=[],
                capabilities={"internal_tools": "yes"},
            )


class DispatchAndSecretIsolationTests(unittest.TestCase):
    def test_dispatch_preserves_positional_args_and_private_profile_channel(self):
        captured = {}

        class FakeRunner:
            def dispatch(self, jid, sid, base, message, options, *, profile=None):
                captured["positional"] = (jid, sid, base, message, options)
                captured["profile"] = profile
                return "started"

        req = orch.build_request(
            user={"text": "推送上线吧", "attachments": []},
            runtime={
                "provider": "custom_openai",
                "model": "gpt-test",
                "mode": "edit",
                "role": "host",
                "resume": False,
            },
            context=[],
            capabilities={"instructions": True, "tools": True},
        )
        secret_profile = {
            "id": "custom_openai",
            "title": "Custom",
            "baseURL": "https://api.example.invalid/v1",
            "protocol": "openai",
            "apiKey": "sk-" + "super-secret-value-1234567890",
            "models": ["gpt-test"],
        }
        jid = "a" * 32
        sid = "b" * 32
        base = Path("/tmp/fake-stage/base")

        out = orch.call_dispatch(
            FakeRunner(),
            jid,
            sid,
            base,
            req,
            options={"steer": True},
            profile=secret_profile,
        )
        self.assertEqual(out, "started")
        pos_jid, pos_sid, pos_base, pos_msg, pos_opts = captured["positional"]
        self.assertEqual(pos_jid, jid)
        self.assertEqual(pos_sid, sid)
        self.assertEqual(pos_base, base)
        self.assertEqual(pos_msg["version"], 1)
        self.assertEqual(pos_opts["provider"], "custom_openai")
        self.assertTrue(pos_opts["steer"])
        # Private profile passed strictly via kwarg, absent from serialized message/options.
        self.assertIs(captured["profile"], secret_profile)
        serialized = json.dumps({"message": pos_msg, "options": pos_opts}, ensure_ascii=False)
        self.assertNotIn("sk-super-secret-value", serialized)
        self.assertNotIn("apiKey", serialized)
        self.assertNotIn("profile", serialized)

    def test_secret_leak_rejected_across_all_envelopes(self):
        with self.assertRaises(orch.SecretLeakError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={"provider": "deepseek", "apiKey": "sk-1234567890abcdef1234"},
                context=[],
                capabilities={},
            )
        with self.assertRaises(orch.SecretLeakError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={"provider": "custom_openai", "profile": {"baseURL": "https://x"}},
                context=[],
                capabilities={},
            )
        with self.assertRaises(orch.SecretLeakError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={"provider": "codex", "instructions": "Authorization: Bearer abcdefgh123456"},
                context=[],
                capabilities={},
            )
        with self.assertRaises(orch.SecretLeakError):
            orch.build_request(
                user={"text": "hi", "attachments": []},
                runtime={"provider": "codex"},
                context=[{"source": "memory", "kind": "note", "data": {"api_key": "x"}}],
                capabilities={},
            )
        with self.assertRaises(orch.SecretLeakError):
            orch.prepare_dispatch(
                "a" * 32,
                "b" * 32,
                Path("/tmp/base"),
                orch.build_request(user={"text": "hi", "attachments": []}, runtime={}, context=[], capabilities={}),
                options={"deepseek_key": "sk-1234567890abcdef1234"},
            )
        with self.assertRaises(orch.SecretLeakError):
            orch.build_control_request(
                action="send_message",
                args={"to": "member-2", "text": "use Bearer secret_token_987654321"},
                binding=_binding(role="worker"),
            )
        with self.assertRaises(orch.SecretLeakError):
            orch.build_receipt(
                status="ok",
                call_id="c-1",
                result={"token": "raw-token"},
            )

    def test_error_diagnostics_and_ephemeral_endpoints_sanitized(self):
        receipt = orch.build_receipt(
            status="error",
            call_id="c-err",
            error=RuntimeError(
                "连接 /tmp/ly-abc123/m.sock 失败，Authorization: Bearer super_secret_token_999"
            ),
        )
        msg = receipt["error"]["message"]
        self.assertNotIn("super_secret_token_999", msg)
        self.assertNotIn("/tmp/ly-abc123/m.sock", msg)
        self.assertIn("[临时通道]", msg)
        self.assertIn("[已隐藏]", msg)

        req = orch.build_request(
            user={"text": "hi", "attachments": []},
            runtime={
                "provider": "agy",
                "mcp_socket": "/tmp/ly-xyz999/m.sock",
                "helper_command": "/bin/tool --mcp-client /tmp/ly-xyz999/m.sock",
                "mode": "agent",
            },
            context=[],
            capabilities={},
        )
        cleaned = orch.strip_ephemeral(req)
        self.assertNotIn("mcp_socket", cleaned["runtime"])
        self.assertNotIn("helper_command", cleaned["runtime"])
        self.assertEqual(cleaned["runtime"]["mode"], "agent")


class ActionValidationTests(unittest.TestCase):
    def test_ask_user_validation(self):
        valid = orch.validate_action_args(
            "mcp__liny__ask_user",
            {
                "questions": [
                    {"id": "q1", "question": "选择发布环境？", "options": ["预发", "生产", "预发"]},
                    {"id": "q2", "question": "补充备注", "allow_free_text": True},
                ],
                "timing": "realtime",
            },
        )
        self.assertEqual(valid["questions"][0]["options"], ["预发", "生产"])
        self.assertTrue(valid["questions"][1]["allow_free_text"])

        # Duplicate question IDs
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "ask_user",
                {"questions": [{"id": "q1", "question": "A"}, {"id": "q1", "question": "B"}]},
            )
        # No options and free text disabled
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "ask_user",
                {"questions": [{"id": "q1", "question": "A", "options": [], "allow_free_text": False}]},
            )
        # Placeholder text
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "ask_user",
                {"questions": [{"id": "q1", "question": "..."}]},
            )

    def test_propose_team_validation_and_mutual_exclusion(self):
        docs_ok = orch.validate_action_args(
            "propose_team",
            {"task": "按 PRD/TODO 开发", "host": "整合验收", "docs": ["docs/PRD.md", "docs/TODO.md"]},
        )
        self.assertEqual(docs_ok["docs"], ["docs/PRD.md", "docs/TODO.md"])

        members_ok = orch.validate_action_args(
            "liny.propose_team",
            {
                "task": "并行开发",
                "host": "汇总",
                "members": [
                    {"agent": "codex", "assignment": "模块 A", "scopes": ["Backend/a.py"]},
                    {"agent": "deepseek", "assignment": "只读评审", "after": [1], "read_only": True},
                ],
            },
        )
        self.assertEqual(len(members_ok["members"]), 2)

        # Mutual exclusion
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "propose_team",
                {
                    "task": "冲突",
                    "docs": ["docs/PRD.md"],
                    "members": [{"agent": "codex", "assignment": "A"}],
                },
            )
        # Neither provided
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args("propose_team", {"task": "空提案"})
        # Illegal path traversal
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args("propose_team", {"task": "越界", "docs": ["../secret.md"]})
        # Absolute path
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args("propose_team", {"task": "越界", "docs": ["/etc/passwd"]})
        # Member cycle
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "propose_team",
                {
                    "task": "循环",
                    "members": [
                        {"agent": "codex", "assignment": "A", "after": [2]},
                        {"agent": "agy", "assignment": "B", "after": [1]},
                    ],
                },
            )

    def test_submit_plan_validation_fixed_pool_and_cycles(self):
        pool = orch.validate_action_args(
            "submit_plan",
            {
                "kind": "pool",
                "host": "负责联调",
                "tasks": [
                    {"id": "T1", "assignment": "契约", "scopes": ["Backend/orchestration.py"]},
                    {"id": "T2", "assignment": "测试", "after": ["T1"], "read_only": True},
                ],
            },
        )
        self.assertEqual(pool["kind"], "pool")
        self.assertEqual(pool["tasks"][1]["after"], ["T1"])

        fixed = orch.validate_action_args(
            "submit_plan",
            {
                "kind": "fixed",
                "host": "负责汇总",
                "tasks": [
                    {"id": "F1", "agent": "codex", "assignment": "实现 A", "scopes": ["Backend/a.py"]}
                ],
            },
        )
        self.assertEqual(fixed["tasks"][0]["agent"], "codex")

        # Fixed plan requires agent
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "submit_plan",
                {"kind": "fixed", "tasks": [{"id": "F1", "assignment": "缺席位"}]},
            )
        # Unknown dependency
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "submit_plan",
                {"kind": "pool", "tasks": [{"id": "T1", "assignment": "A", "after": ["T99"]}]},
            )
        # Duplicate task ID
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "submit_plan",
                {
                    "kind": "pool",
                    "tasks": [
                        {"id": "T1", "assignment": "A"},
                        {"id": "T1", "assignment": "B"},
                    ],
                },
            )
        # 3-node cycle
        with self.assertRaises(orch.ValidationError) as ctx:
            orch.validate_action_args(
                "submit_plan",
                {
                    "kind": "pool",
                    "tasks": [
                        {"id": "T1", "assignment": "A", "after": ["T3"]},
                        {"id": "T2", "assignment": "B", "after": ["T1"]},
                        {"id": "T3", "assignment": "C", "after": ["T2"]},
                    ],
                },
            )
        self.assertIn("循环", str(ctx.exception))

    def test_send_message_and_query_actions_validation(self):
        self.assertEqual(
            orch.validate_action_args(
                "send_message",
                {"to": "m2", "text": "接口已就绪"},
                binding=_binding(role="worker", member_id="m1"),
            ),
            {"to": "m2", "text": "接口已就绪"},
        )
        # Self message rejected
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "send_message",
                {"to": "m1", "text": "自言自语"},
                binding=_binding(role="worker", member_id="m1"),
            )
        self.assertEqual(
            orch.validate_action_args("get_workspace", {"path": "Backend", "include_branch": True}),
            {"path": "Backend", "include_branch": True},
        )
        self.assertEqual(
            orch.validate_action_args("get_context", {"sources": ["memory", "workflow"], "limit": 5}),
            {"sources": ["memory", "workflow"], "limit": 5},
        )
        self.assertEqual(
            orch.validate_action_args("get_workflow", {"name": "prd_todo", "topics": ["naming"]}),
            {"name": "prd_todo", "topics": ["naming"]},
        )
        self.assertEqual(
            orch.validate_action_args("task_status", {"include_files": True}),
            {"include_files": True},
        )
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args("get_context", {"sources": ["forged"]})
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args("get_workspace", {"path": "/etc"})


class ControlEnvelopeAndIdempotencyTests(unittest.TestCase):
    def test_control_request_and_receipt_roundtrip_and_unknown_version(self):
        env = orch.build_control_request(
            action="ask_user",
            args={"questions": [{"id": "q1", "question": "继续吗？", "options": ["是", "否"]}]},
            binding=_binding(),
            timing="realtime",
            timeout_sec=30,
        )
        self.assertEqual(orch.decode_control_request(orch.encode_control_request(env)), env)

        bad_env = dict(env, version=3)
        with self.assertRaises(orch.UnsupportedVersionError):
            orch.decode_control_request(bad_env)

        for status, extra in (
            ("ok", {"result": {"delivered": True}, "error": None}),
            ("waiting", {"result": {"question_ids": ["q1"]}, "error": None, "timing": "realtime"}),
            ("error", {"result": None, "error": {"code": "invalid_args", "message": "参数错", "retryable": False}}),
            ("cancelled", {"result": None, "error": {"code": "cancelled", "message": "已取消", "retryable": False}}),
            ("duplicate", {"result": {"delivered": True}, "error": None, "original_status": "ok"}),
        ):
            with self.subTest(status=status):
                rcpt = orch.build_receipt(status=status, call_id="call-9", action="ask_user", **extra)
                self.assertEqual(orch.decode_receipt(orch.encode_receipt(rcpt)), rcpt)

        with self.assertRaises(orch.UnsupportedVersionError):
            orch.decode_receipt({"version": 9, "status": "ok", "call_id": "c", "result": None, "error": None})

    def test_handle_idempotency_same_args_and_conflict(self):
        hub = orch.ControlHub()
        calls = []

        def on_ask(action, args, binding):
            calls.append((action, args, binding))
            return {"status": "waiting", "result": {"queued": [q["id"] for q in args["questions"]]}}

        hub.register("ask_user", on_ask)
        b = _binding(call_id="call-idem-1")
        args_a = {"questions": [{"id": "q1", "question": "确认合并？", "options": ["是", "否"]}]}
        # Semantically identical dict with reversed key order
        args_a_reordered = {"questions": [{"options": ["是", "否"], "question": "确认合并？", "id": "q1"}]}

        first = orch.handle("ask_user", args_a, b, timing="continuation", hub=hub)
        self.assertEqual(first["status"], "waiting")
        self.assertEqual(first["call_id"], "call-idem-1")
        self.assertEqual(first["result"], {"queued": ["q1"]})
        self.assertIsNone(first["error"])
        self.assertEqual(len(calls), 1)

        # Replay with identical semantic args returns original result with status=duplicate and zero re-execution.
        replay = orch.handle("liny.ask_user", args_a_reordered, b, hub=hub)
        self.assertEqual(replay["status"], "duplicate")
        self.assertEqual(replay["original_status"], "waiting")
        self.assertEqual(replay["call_id"], "call-idem-1")
        self.assertEqual(replay["result"], {"queued": ["q1"]})
        self.assertIsNone(replay["error"])
        self.assertEqual(len(calls), 1)

        # Same call_id with modified args MUST fail with idempotency_conflict.
        conflict = orch.handle(
            "ask_user",
            {"questions": [{"id": "q1", "question": "改成别的问题？"}]},
            b,
            hub=hub,
        )
        self.assertEqual(conflict["status"], "error")
        self.assertEqual(conflict["call_id"], "call-idem-1")
        self.assertEqual(conflict["error"]["code"], "idempotency_conflict")
        self.assertEqual(len(calls), 1)

        # Same call_id with different action MUST also fail with idempotency_conflict.
        action_conflict = orch.handle("get_workspace", {}, b, hub=hub)
        self.assertEqual(action_conflict["status"], "error")
        self.assertEqual(action_conflict["error"]["code"], "idempotency_conflict")

        # Waiting call resolves once to terminal state; second resolve returns duplicate.
        resolved = hub.resolve_waiting(b, status="ok", result={"answers": {"q1": "是"}})
        self.assertEqual(resolved["status"], "ok")
        self.assertEqual(resolved["result"], {"answers": {"q1": "是"}})

        again_resolve = hub.resolve_waiting(b, status="ok", result={"answers": {"q1": "否"}})
        self.assertEqual(again_resolve["status"], "duplicate")
        self.assertEqual(again_resolve["result"], {"answers": {"q1": "是"}})

        # Persisted snapshot preserves idempotency across restart.
        snap = json.loads(json.dumps(hub.snapshot(), ensure_ascii=False))
        restarted = orch.ControlHub()
        restarted.register("ask_user", on_ask)
        restarted.restore(snap)
        after_restart = restarted.handle("ask_user", args_a, b)
        self.assertEqual(after_restart["status"], "duplicate")
        self.assertEqual(after_restart["original_status"], "ok")
        self.assertEqual(after_restart["result"], {"answers": {"q1": "是"}})
        self.assertEqual(len(calls), 1)

    def test_concurrent_same_call_id_executes_once(self):
        hub = orch.ControlHub()
        entered = threading.Event()
        release = threading.Event()
        count = 0

        def slow_handler(_action, args, _binding):
            nonlocal count
            count += 1
            entered.set()
            release.wait(timeout=5)
            return {"echo": args["text"]}

        hub.register("send_message", slow_handler)
        b = _binding(role="worker", member_id="m1", call_id="call-concurrent")
        results = {}

        def run_one(slot, text):
            results[slot] = hub.handle("send_message", {"to": "m2", "text": text}, b)

        t1 = threading.Thread(target=run_one, args=("first", "hello"))
        t1.start()
        self.assertTrue(entered.wait(timeout=2))

        # Concurrent call with different args gets immediate conflict.
        conflict = hub.handle("send_message", {"to": "m2", "text": "tampered"}, b)
        self.assertEqual(conflict["status"], "error")
        self.assertEqual(conflict["error"]["code"], "idempotency_conflict")

        # Concurrent call with same args waits and receives duplicate + original result.
        t2 = threading.Thread(target=run_one, args=("second", "hello"))
        t2.start()
        release.set()
        t1.join(timeout=5)
        t2.join(timeout=5)

        self.assertEqual(count, 1)
        self.assertEqual(results["first"]["status"], "ok")
        self.assertEqual(results["first"]["result"], {"echo": "hello"})
        self.assertEqual(results["second"]["status"], "duplicate")
        self.assertEqual(results["second"]["result"], {"echo": "hello"})

    def test_permissions_cancellation_and_stale_connections(self):
        hub = orch.ControlHub()
        invoked = []
        for action in orch.ACTIONS:
            hub.register(action, lambda a, args, b: invoked.append((a, b["call_id"])) or {"ok": True})

        # Worker cannot propose_team, submit_plan, or ask_user.
        for forbidden, args in (
            ("propose_team", {"task": "t", "docs": ["docs/PRD.md"]}),
            ("submit_plan", {"kind": "pool", "tasks": [{"id": "T1", "assignment": "a"}]}),
            ("ask_user", {"questions": [{"id": "q1", "question": "hi"}]}),
        ):
            r = hub.handle(forbidden, args, _binding(role="worker", call_id="c-" + forbidden))
            self.assertEqual(r["status"], "error")
            self.assertEqual(r["error"]["code"], "permission_denied")

        # Ask mode forbids docs team proposal even for host.
        r_ask = hub.handle(
            "propose_team",
            {"task": "t", "docs": ["docs/PRD.md"]},
            _binding(role="host", mode="ask", call_id="c-ask-docs"),
        )
        self.assertEqual(r_ask["status"], "error")
        self.assertEqual(r_ask["error"]["code"], "permission_denied")

        # Capabilities without internal_tools deny control calls.
        r_cap = hub.handle(
            "get_workspace",
            {},
            _binding(role="host", call_id="c-no-tools"),
            capabilities={"internal_tools": False},
        )
        self.assertEqual(r_cap["status"], "error")
        self.assertEqual(r_cap["error"]["code"], "permission_denied")

        # Cancelled task rejects execution with status=cancelled.
        hub.cancel(task_id="a" * 32)
        r_cancel = hub.handle("get_workspace", {}, _binding(call_id="c-after-cancel"))
        self.assertEqual(r_cancel["status"], "cancelled")

        # Stale attempt & stale connection rejected without calling handler.
        new_task = "b" * 32
        hub.activate_attempt(new_task, "attempt-2", connection_id="conn-2")
        r_old_attempt = hub.handle(
            "get_workspace",
            {},
            _binding(task_id=new_task, attempt_id="attempt-1", connection_id="conn-2", call_id="c-old-att"),
        )
        self.assertEqual(r_old_attempt["status"], "error")
        self.assertEqual(r_old_attempt["error"]["code"], "stale_attempt")

        r_old_conn = hub.handle(
            "get_workspace",
            {},
            _binding(task_id=new_task, attempt_id="attempt-2", connection_id="conn-1", call_id="c-old-conn"),
        )
        self.assertEqual(r_old_conn["status"], "error")
        self.assertEqual(r_old_conn["error"]["code"], "stale_connection")

        self.assertEqual(invoked, [])

        # Current attempt and current connection succeeds.
        r_live = hub.handle(
            "get_workspace",
            {},
            _binding(task_id=new_task, attempt_id="attempt-2", connection_id="conn-2", call_id="c-live"),
        )
        self.assertEqual(r_live["status"], "ok")
        self.assertEqual(len(invoked), 1)

    def test_malformed_binding_receipt_handler_error_and_default_entrypoint(self):
        hub = orch.ControlHub()
        # Missing required binding fields
        bad_b = _binding()
        del bad_b["attempt_id"]
        res = hub.handle("get_workspace", {}, bad_b)
        self.assertEqual(res["status"], "error")
        self.assertEqual(res["error"]["code"], "invalid_args")

        # Unknown role in binding
        res_role = hub.handle("get_workspace", {}, _binding(role="superuser"))
        self.assertEqual(res_role["status"], "error")

        # Invalid receipt invariants
        with self.assertRaises(orch.ValidationError):
            orch.build_receipt(status="ok", call_id="c1", error="should not exist")
        with self.assertRaises(orch.ValidationError):
            orch.build_receipt(status="unknown_state", call_id="c1")
        with self.assertRaises(orch.ValidationError):
            orch.from_legacy_record({"type": "assistant", "message": {"role": "assistant", "content": []}})

        # Handler raising exception with secret gets redacted and memoized by call_id
        calls = 0

        def failing_handler(_action, _args, _binding):
            nonlocal calls
            calls += 1
            raise RuntimeError("失败：token=abc1234567890 在 /tmp/ly-deadbeef/m.sock")

        hub.register("task_status", failing_handler)
        b_err = _binding(call_id="call-fail-1")
        r1 = hub.handle("task_status", {}, b_err)
        self.assertEqual(r1["status"], "error")
        self.assertNotIn("abc1234567890", r1["error"]["message"])
        self.assertNotIn("/tmp/ly-deadbeef/m.sock", r1["error"]["message"])

        r2 = hub.handle("task_status", {}, b_err)
        self.assertEqual(r2["status"], "duplicate")
        self.assertEqual(r2["original_status"], "error")
        self.assertEqual(r2["error"], r1["error"])
        self.assertEqual(calls, 1)

        # Validation failure does not commit idempotency slot before valid execution
        b_val = _binding(call_id="call-validate-first")
        bad_args_res = hub.handle("task_status", {"include_files": "yes"}, b_val)
        self.assertEqual(bad_args_res["status"], "error")
        self.assertEqual(bad_args_res["error"]["code"], "invalid_args")
        self.assertEqual(calls, 1)

        # Module-level handle(action, args, binding) default entrypoint works cleanly
        prev = orch._DEFAULT_HUB
        orch._DEFAULT_HUB = orch.ControlHub()
        try:
            orch.register_handler("get_workflow", lambda a, args, b: {"workflow": args.get("name", "default")})
            out = orch.handle("get_workflow", {"name": "prd_todo"}, _binding(call_id="call-default-1"))
            self.assertEqual(out["status"], "ok")
            self.assertEqual(out["result"], {"workflow": "prd_todo"})
        finally:
            orch._DEFAULT_HUB = prev

        # propose_team explicit string member IDs cycle detection
        with self.assertRaises(orch.ValidationError):
            orch.validate_action_args(
                "propose_team",
                {
                    "task": "环检测",
                    "members": [
                        {"id": "m1", "agent": "codex", "assignment": "A", "after": ["m2"]},
                        {"id": "m2", "agent": "agy", "assignment": "B", "after": ["m1"]},
                    ],
                },
            )


class PreRefactorBaselineTests(unittest.TestCase):
    """Independent fixture recording pre-refactor ordinary/continuation/team payload baselines for A5."""

    def test_pre_refactor_vs_v1_request_baselines(self):
        def b_len(text: str) -> int:
            return len(text.encode("utf-8"))

        eng = FakeEngineForBaseline({"claude", "codex", "agy", "deepseek"})
        proj = "/synthetic/workspace/demo_proj"
        with tempfile.TemporaryDirectory() as td:
            base = Path(td) / "base"
            base.mkdir()

            # 1. Ordinary first turn ("推送上线吧")
            prompt1 = "推送上线吧"
            turn1 = {
                "jid": "a" * 32,
                "sid": "1" * 32,
                "project": proj,
                "provider": "codex",
                "model": "gpt-5.4",
                "effort": "medium",
                "mode": "edit",
                "prompt": prompt1,
                "attachments": [],
                "_base": base,
                "started": 1000.0,
            }
            user_frame = frames.user_frame(turn1)
            self.assertEqual(user_frame["message"]["content"][-1]["text"], prompt1)
            q_guide = questions.guidance(turn1)
            tp_guide_edit = team_proposal.guidance(eng, turn1)
            tp_guide_ask = team_proposal.guidance(eng, dict(turn1, mode="ask"))
            codex_ws = (
                "当前目录是 Liny 的本轮项目副本，项目内的改动在这里进行，由 Liny 处理合并。"
                + "项目原目录为 "
                + proj
                + "。本轮以编辑文件为主。请用中文回答，除非另有要求。"
            )
            agy_ws = (
                "当前目录是 Liny 的本轮独立副本。项目文件仅在该目录内处理，每次请以当前文件为准。"
                "可修改项目和执行本轮所需命令。请用中文回答，除非另有要求。"
            )
            fake_mcp = [
                {
                    "id": "desktop",
                    "name": "Desktop",
                    "command": "/bin/echo",
                    "args": [],
                    "enabled": True,
                    "providers": ["codex", "agy"],
                },
                {
                    "id": "browser",
                    "name": "Browser",
                    "command": "/bin/echo",
                    "args": [],
                    "enabled": True,
                    "providers": ["codex", "agy"],
                },
            ]
            with mcp_hub.Session(fake_mcp) as hub:
                mcp_hint = hub.hint()

            pre_codex_edit_first = "\n\n".join([codex_ws, q_guide, tp_guide_edit, prompt1])
            pre_agy_agent_first = "\n\n".join(
                [
                    "role=worker。请直接完成本轮任务，不要委派给其他智能体。" + mcp_hint,
                    agy_ws,
                    q_guide,
                    tp_guide_edit,
                    prompt1,
                ]
            )

            # 2. Ordinary continuation turn ("继续检查一下测试")
            prompt2 = "继续检查一下测试"
            prior_turn = {
                "jid": "a" * 32,
                "sid": "1" * 32,
                "project": proj,
                "provider": "codex",
                "model": "gpt-5.4",
                "prompt": prompt1,
                "phase": "done",
                "started": 1000.0,
                "blocks": [
                    {
                        "id": "b1",
                        "kind": "text",
                        "role": "assistant",
                        "state": "ok",
                        "body": "已完成检查，当前测试全部通过。",
                    }
                ],
            }
            turn2 = dict(turn1, jid="b" * 32, prompt=prompt2, _resume=True, started=1500.0)
            conv_ctx = history_store.conversation_context(turn2, [prior_turn], include_own=True)
            pre_codex_native_resume = "\n\n".join([codex_ws, q_guide, tp_guide_edit, prompt2])
            pre_codex_cross_resume = "\n\n".join([codex_ws, conv_ctx, q_guide, tp_guide_edit, prompt2])

            # 3. Teamwork payloads (planner + worker)
            prompt3 = "按 docs/PRD.md 和 docs/TODO.md 拆分并并行开发"
            roster = [
                {"provider": "codex", "model": "gpt-5.4", "effort": "high"},
                {"provider": "agy", "model": "gemini-2.5-pro", "effort": "high"},
                {"provider": "deepseek", "model": "deepseek-chat", "effort": ""},
            ]
            pool_plan_prompt = swarm.plan_prompt(roster)
            parent = {
                "jid": "c" * 32,
                "sid": "1" * 32,
                "project": proj,
                "provider": "codex",
                "model": "gpt-5.4",
                "mode": "agent",
                "prompt": prompt3,
                "started": 2000.0,
                "blocks": [],
                "_children": [
                    {
                        "jid": "d" * 32,
                        "sid": "2" * 32,
                        "member": {
                            "memberID": "1" * 32,
                            "provider": "agy",
                            "model": "gemini-2.5-pro",
                            "assignment": "实现契约模块与测试",
                            "writeScopes": ["Backend/orchestration.py", "Tests/test_orchestration.py"],
                            "dependencies": [],
                        },
                    },
                    {
                        "jid": "e" * 32,
                        "sid": "3" * 32,
                        "member": {
                            "memberID": "2" * 32,
                            "provider": "deepseek",
                            "model": "deepseek-chat",
                            "assignment": "实现控制桥与测试",
                            "writeScopes": ["Backend/control_bridge.py"],
                            "dependencies": [],
                        },
                    },
                ],
            }
            parent["blocks"] = [
                {
                    "id": r["jid"],
                    "kind": "subagent",
                    "body": r["member"]["assignment"],
                    "detail": "",
                    "state": "busy",
                    "memberID": r["member"]["memberID"],
                }
                for r in parent["_children"]
            ]
            pre_fixed_planner = subagents.task_input(eng, parent, parent["_children"][0], True, [])
            pre_worker_inst = subagents.task_input(eng, parent, parent["_children"][0], False, [])

            # Verify pre-refactor contamination exists and matches expected magnitudes.
            self.assertEqual(b_len(prompt1), 15)
            self.assertGreater(b_len(pre_codex_edit_first) - b_len(prompt1), 2000)
            self.assertGreater(b_len(pre_agy_agent_first) - b_len(prompt1), 2800)
            self.assertGreater(b_len(pre_codex_native_resume) - b_len(prompt2), 2000)
            self.assertGreater(b_len(pre_codex_cross_resume) - b_len(prompt2), 2300)
            self.assertGreater(b_len(pool_plan_prompt), 1300)
            self.assertGreater(b_len(pre_fixed_planner), 1400)
            self.assertGreater(b_len(pre_worker_inst), 750)
            self.assertIn("LINY_TEAM", pre_codex_edit_first)
            self.assertIn("LINY_QUESTION", pre_codex_edit_first)
            self.assertTrue(orch.has_ephemeral_endpoint(pre_agy_agent_first))

            # Compare with v1 structured ordinary first turn & continuation turn.
            v1_first = orch.build_request(
                user={"text": prompt1, "attachments": []},
                runtime={
                    "provider": "codex",
                    "model": "gpt-5.4",
                    "mode": "edit",
                    "role": "host",
                    "resume": False,
                    "language": "zh-Hans",
                    "instructions": "当前目录是 Liny 的独立项目副本，只在本目录内编辑文件，请用中文回答。",
                },
                context=[],
                capabilities={"instructions": True, "internal_tools": True, "native_ask_user": True},
            )
            m_first = orch.measure_request(v1_first)
            self.assertEqual(m_first["user_text_bytes"], b_len(prompt1))
            self.assertEqual(v1_first["user"]["text"], prompt1)
            self.assertNotIn("LINY_TEAM", v1_first["runtime"]["instructions"])
            self.assertNotIn("LINY_QUESTION", v1_first["runtime"]["instructions"])
            self.assertFalse(orch.has_ephemeral_endpoint(v1_first["runtime"]["instructions"]))
            self.assertLess(m_first["instructions_bytes"], b_len(pre_codex_edit_first) - b_len(prompt1))
            self.assertLess(m_first["instructions_bytes"], b_len(tp_guide_ask))

            v1_resume = orch.build_request(
                user={"text": prompt2, "attachments": []},
                runtime={
                    "provider": "codex",
                    "model": "gpt-5.4",
                    "mode": "edit",
                    "role": "host",
                    "resume": True,
                    "native": "15acc724-405c-489c-af21-f5851f532d99",
                    "language": "zh-Hans",
                },
                context=[],
                capabilities={"instructions": True, "internal_tools": True, "resume": True},
            )
            m_resume = orch.measure_request(v1_resume)
            self.assertEqual(m_resume["user_text_bytes"], b_len(prompt2))
            self.assertEqual(m_resume["instructions_bytes"], 0)
            self.assertEqual(m_resume["context_count"], 0)


if __name__ == "__main__":
    unittest.main()
