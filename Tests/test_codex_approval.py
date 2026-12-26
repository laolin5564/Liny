"""Offline approval mapping tests with synthetic Codex app-server messages."""

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from codex_approval import prepare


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
