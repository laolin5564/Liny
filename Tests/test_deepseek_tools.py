"""Exercise DeepSeek's tool boundary offline with a disposable Liny store."""

import json
import os
import stat
import sys
import threading
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import custom_api_wire
from deepseek_tools import (
    CONTROL_ACTIONS,
    ROLE_ACTIONS,
    Tools,
    control_schemas,
    environment,
)

SERVER = """
import json, sys, time
for line in sys.stdin:
    row = json.loads(line)
    if 'id' not in row:
        continue
    result = {}
    if row["method"] == "tools/list":
        result = {"tools":[{"name":"echo", "inputSchema":{"type":"object"}}]}
    if row["method"] == "tools/call":
        params = row["params"]
        assert params["name"] == "echo"
        args = params["arguments"]
        if "marker" in args:
            open(args["marker"], "w").close()
            time.sleep(8)
        result = {"content":[{"type":"text", "text":args["word"]},
                             {"type":"image", "data":"synthetic"}],
                  "isError": args.get("error", False)}
    print(json.dumps({"jsonrpc":"2.0", "id":row["id"], "result":result}), flush=True)
"""


class ToolTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.workspace = self.root / "工作副本"
        self.workspace.mkdir()
        self.stage = self.root / "Runs" / ("a" * 32)
        self.stage.mkdir(parents=True)
        self.file = self.workspace / "文件.txt"
        self.file.write_bytes("测试\r\n文本\r\n测试\r\n".encode())
        self.stop = False

    def tools(self, mode):
        return Tools(self.workspace, self.stage, mode, lambda: self.stop)

    @staticmethod
    def names(tools):
        return [item["function"]["name"] for item in tools.schemas]

    def test_mode_contracts(self):
        expected = ["list_directory", "read_file", "search_files"]
        for mode, new in (
            ("ask", []),
            ("edit", ["write_file", "replace_text"]),
            ("agent", ["run_command"]),
        ):
            expected.extend(new)
            with self.subTest(mode=mode), self.tools(mode) as tools:
                self.assertEqual(self.names(tools), expected)
                for spec in json.loads(json.dumps(tools.schemas)):
                    self.assertEqual(spec["type"], "function")
                    self.assertEqual(spec["function"]["parameters"]["type"], "object")
                if mode != "agent":
                    self.assertIn(
                        "错误", tools.call("run_command", {"command": "touch x"})
                    )
                if mode == "ask":
                    self.assertIn(
                        "错误", tools.call("write_file", {"path": "x", "content": "x"})
                    )
        self.assertFalse((self.workspace / "x").exists())
        with self.assertRaises(ValueError):
            self.tools("unknown")

    def test_output_paging_preserves_unicode_newlines_and_chunk_boundaries(self):
        marker = "跨页目标"
        prefix = "甲" * 65534
        raw = prefix + marker + "\r\n第二行🚲\r\n" + "乙" * 20000
        with self.tools("ask") as tools:
            short, key = tools.preview(raw)
            self.assertEqual(len(short), tools.inline)
            self.assertTrue(short.startswith("甲") and short.endswith("乙"))
            self.assertNotIn(marker, short)
            self.assertIn("search_tool_output", self.names(tools))
            self.assertTrue(tools.parallel("read_tool_output"))
            saved = self.stage / "ToolOutput" / (key + ".txt")
            self.assertEqual(saved.read_bytes(), raw.encode())
            self.assertEqual(stat.S_IMODE(saved.stat().st_mode) & 0o077, 0)
            self.assertEqual(stat.S_IMODE(saved.parent.stat().st_mode) & 0o077, 0)
            params = dict(output_id=key)
            self.assertEqual(
                tools.call("read_tool_output", dict(params, start_line=2, end_line=2)),
                "第二行🚲\r\n",
            )
            self.assertEqual(
                tools.call("read_tool_output", dict(params, start_char=65535, end_char=65538)),
                marker,
            )
            page = tools.call("read_tool_output", params)
            self.assertIn("start_char=", page)
            self.assertLessEqual(len(page), tools.inline)
            results = tools.call("search_tool_output", dict(params, query=marker))
            self.assertIn(marker, results)
            self.assertIn("65535", results)
            many = tools.call("search_tool_output", dict(params, query="甲"))
            self.assertIn("start_char=", many)
            self.assertLessEqual(len(many), tools.inline)
            none = tools.call("search_tool_output", dict(params, query=marker, start_char=65536))
            self.assertIn("未找到", none)
            for args in (
                dict(params, start_char=0), dict(params, start_line=1, start_char=1),
                dict(params, start_char=5, end_char=3), dict(output_id="../../文件.txt"),
            ):
                self.assertTrue(tools.call("read_tool_output", args).startswith("错误："))
            saved.unlink()
            saved.symlink_to(self.file)
            self.assertTrue(tools.call("read_tool_output", params).startswith("错误："))
            self.stop = True
            self.assertIn("停止", tools.call("search_tool_output", dict(params, query="甲")))

    def test_output_access_is_scoped_and_failures_do_not_create_invalid_handles(self):
        with self.tools("ask") as source:
            _, key = source.preview("一" * 50000)
        with self.tools("ask") as fresh:
            with patch("deepseek_tools._save_output", return_value=None):
                excerpt, missing = fresh.preview("失败" * 50000)
            self.assertIsNone(missing)
            self.assertIn("未能保存", excerpt)
            self.assertLessEqual(len(excerpt), fresh.inline)
            self.assertNotIn("read_tool_output", self.names(fresh))
            fresh.preview("二" * 50000)
            result = fresh.call("read_tool_output", dict(output_id=key))
            self.assertTrue(result.startswith("错误："))

    def test_concurrency_allowlist_excludes_commands_writes_and_mcp(self):
        with self.tools("agent") as tools:
            for name in ("read_file", "list_directory", "search_files"):
                self.assertTrue(tools.parallel(name))
            for name in ("write_file", "replace_text", "run_command", "unknown_mcp"):
                self.assertFalse(tools.parallel(name))
            tools.remote.add("read_file")
            self.assertFalse(tools.parallel("read_file"))

    def test_read_list_search_and_input_errors(self):
        (self.workspace / "子目录").mkdir()
        (self.workspace / "子目录/other").write_text("文本记录")
        (self.workspace / "binary").write_bytes(b"\0data")
        with self.tools("ask") as tools:
            self.assertIn("子目录/", tools.call("list_directory", {}))
            self.assertEqual(
                tools.call(
                    "read_file",
                    {"path": self.file.name, "start_line": 2, "end_line": 2},
                ),
                "文本\r\n",
            )
            hits = tools.call("search_files", {"query": "文本"})
            self.assertEqual(
                hits.splitlines(), ["文件.txt:2:文本", "子目录/other:1:文本记录"]
            )
            for args in [
                None,
                {},
                {"path": False},
                {"path": "binary"},
                {"path": "文件.txt", "start_line": True},
                {"path": "文件.txt", "start_line": 2, "end_line": 1},
                {"path": "文件.txt", "wrong": 1},
            ]:
                self.assertTrue(tools.call("read_file", args).startswith("错误："))
            self.assertTrue(tools.call("__dict__", {}).startswith("错误："))

    def test_edit_preserves_newlines_mode_and_other_files(self):
        self.file.chmod(0o755)
        with self.tools("edit") as tools:
            args = {"path": self.file.name, "new_text": "替换"}
            for old in ("测试", "未出现", ""):
                self.assertIn(
                    "错误", tools.call("replace_text", {**args, "old_text": old})
                )
            self.assertNotIn(
                "错误", tools.call("replace_text", {**args, "old_text": "文本"})
            )
            self.assertEqual(
                self.file.read_bytes(), "测试\r\n替换\r\n测试\r\n".encode()
            )
            self.assertEqual(stat.S_IMODE(self.file.stat().st_mode), 0o755)
            tools.call("write_file", {"path": "新目录/new", "content": "new"})
            self.assertEqual((self.workspace / "新目录/new").read_text(), "new")
            self.stop = True
            self.assertIn(
                "停止",
                tools.call("write_file", {"path": "新目录/new", "content": "late"}),
            )
            self.assertEqual((self.workspace / "新目录/new").read_text(), "new")

    def test_relative_paths_and_symlink_containment(self):
        outside = self.root / "outside"
        outside.write_text("outside-only")
        (self.workspace / "link").symlink_to("..")
        (self.workspace / "file-link").symlink_to("../outside")
        with self.tools("agent") as tools:
            for path in (str(outside), "../outside", "link/outside", "file-link"):
                self.assertIn("错误", tools.call("read_file", {"path": path}))
                self.assertIn(
                    "错误", tools.call("write_file", {"path": path, "content": "x"})
                )
            self.assertNotIn(
                "outside-only", tools.call("search_files", {"query": "outside-only"})
            )
            self.assertIn(
                "错误",
                tools.call("run_command", {"cwd": "link", "command": "touch bad"}),
            )
        self.assertFalse((self.root / "bad").exists())
        self.assertEqual(outside.read_text(), "outside-only")

    def test_command_directory_failure_and_ambient_credentials(self):
        (self.workspace / "sub").mkdir()
        injected = {"DEEPSEEK_API_KEY": "fake-value", "OTHER_TOKEN": "fake-value"}
        with patch.dict(os.environ, injected), self.tools("agent") as tools:
            self.assertTrue(environment().keys().isdisjoint(injected))
            text = tools.call(
                "run_command",
                {
                    "cwd": "sub",
                    "command": 'touch ok; print "$PWD $DEEPSEEK_API_KEY $OTHER_TOKEN"',
                },
            )
            self.assertIn("退出码 0", text)
            self.assertNotIn("fake-value", text)
            self.assertTrue((self.workspace / "sub/ok").exists())
            error = tools.call("run_command", {"command": "echo 失败 >&2; exit 9"})
            self.assertTrue(error.startswith("错误：退出码 9"))
            self.assertIn("失败", error)

    def test_cancel_silent_process_group(self):
        marker = self.workspace / "started"
        with Tools(self.workspace, self.stage, "agent", marker.exists) as tools:
            start = time.monotonic()
            result = tools.call(
                "run_command", {"command": "touch started; sleep 8; touch late"}
            )
            self.assertIn("已停止", result)
            self.assertLess(time.monotonic() - start, 4)
        self.assertFalse((self.workspace / "late").exists())

    def mcp_profile(self):
        server = {
            "id": "browser",
            "name": "test",
            "enabled": True,
            "providers": ["deepseek"],
            "command": sys.executable,
            "args": ["-I", "-B", "-c", SERVER],
        }
        profile = {
            "enabled": True,
            "servers": [server, {**server, "id": "desktop", "providers": ["other"]}],
        }
        (self.root / "Tools.json").write_text(json.dumps(profile))
        (self.workspace / "Tools.json").write_text(
            json.dumps({"enabled": True, "servers": [{**server, "id": "desktop"}]})
        )

    def test_mcp_uses_only_desktop_grants_for_this_provider(self):
        self.mcp_profile()
        for mode in ("ask", "edit"):
            with self.tools(mode) as tools:
                self.assertNotIn("browser_echo", self.names(tools))
        with self.tools("agent") as tools:
            self.assertIn("browser_echo", self.names(tools))
            self.assertNotIn("desktop_echo", self.names(tools))
            self.assertEqual(tools.call("browser_echo", {"word": "成功"}), "成功")
            self.assertEqual(
                tools.call("browser_echo", {"word": "失败", "error": True}),
                "错误：失败",
            )
            self.assertIn("错误", tools.call("desktop_echo", {"word": "disabled"}))
        self.assertFalse(Path(tools.hub.path).exists())

    def test_cancel_mcp_wait_and_close_session(self):
        self.mcp_profile()
        marker = self.root / "mcp-started"
        with Tools(self.workspace, self.stage, "agent", marker.exists) as tools:
            start = time.monotonic()
            text = tools.call("browser_echo", {"marker": str(marker), "word": "late"})
            self.assertIn("已停止", text)
        self.assertLess(time.monotonic() - start, 4)
        self.assertFalse(Path(tools.hub.path).exists())
        self.assertIsNotNone(tools.hub.clients[0].process.returncode)


class _StubControl:
    def __init__(self, handler=None):
        self.calls = []
        self.cancelled_ids = []
        self.handler = handler

    def handle(self, action, args, binding):
        self.calls.append((action, args, binding))
        if self.handler is not None:
            return self.handler(action, args, binding)
        return {
            "status": "ok",
            "call_id": binding["call_id"],
            "result": {"action": action, "echo": args, "role": binding["role"]},
            "error": None,
        }

    def cancel(self, call_id):
        self.cancelled_ids.append(call_id)


class _FakeHistory:
    def __init__(self, images=True):
        self.images = ["img-1"] if images else []


class OrchestrationControlToolTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.workspace = self.root / "工作副本"
        self.workspace.mkdir()
        self.stage = self.root / "Runs" / ("b" * 32)
        self.stage.mkdir(parents=True)
        (self.workspace / "readme.txt").write_text("项目说明\n", encoding="utf-8")
        self.stop = False

    def binding(self, role="host", **extra):
        return {
            "project_id": "proj-1",
            "session_id": "sess-1",
            "task_id": "task-1",
            "attempt_id": "att-1",
            "role": role,
            **extra,
        }

    def make_tools(
        self,
        *,
        mode="edit",
        role="host",
        capabilities=None,
        binding=None,
        control=None,
        history=None,
        cancelled=None,
    ):
        ctrl = _StubControl() if control is None else control
        bind = self.binding(role) if binding is None else binding
        return (
            Tools(
                self.workspace,
                self.stage,
                mode,
                cancelled or (lambda: self.stop),
                history=history,
                role=role,
                capabilities=capabilities,
                binding=bind,
                control=ctrl,
            ),
            ctrl,
        )

    @staticmethod
    def names(tools):
        return [item["function"]["name"] for item in tools.schemas]

    def test_control_schemas_and_role_restrictions(self):
        identity_keys = {
            "project_id",
            "session_id",
            "task_id",
            "attempt_id",
            "call_id",
            "role",
            "sender",
            "sender_id",
        }
        for role, expected_actions in ROLE_ACTIONS.items():
            for mode in ("ask", "edit", "agent"):
                with self.subTest(role=role, mode=mode):
                    tools, ctrl = self.make_tools(mode=mode, role=role)
                    with tools:
                        exposed = [n for n in self.names(tools) if n in CONTROL_ACTIONS]
                        self.assertEqual(tuple(exposed), expected_actions)
                        for spec in tools.control_tools.values():
                            params = spec["function"]["parameters"]
                            self.assertEqual(params["type"], "object")
                            self.assertIs(params["additionalProperties"], False)
                            self.assertTrue(
                                identity_keys.isdisjoint(params["properties"].keys())
                            )
                            self.assertFalse(tools.parallel(spec["function"]["name"]))
                        # Unauthorized actions are rejected without invoking control.
                        forbidden = set(CONTROL_ACTIONS) - set(expected_actions)
                        for action in forbidden:
                            receipt = tools.call_control(action, {}, call_id=f"deny-{action}")
                            self.assertEqual(receipt["status"], "error")
                            self.assertEqual(receipt["call_id"], f"deny-{action}")
                            self.assertIsNone(receipt["result"])
                            self.assertIn("角色", receipt["error"])
                        self.assertEqual(ctrl.calls, [])

        # Capability narrowing works and never escalates beyond role permissions.
        worker_tools, _ = self.make_tools(
            role="worker",
            capabilities={
                "tools": True,
                "internal_tools": True,
                "actions": ["submit_plan", "send_message", "task_status"],
                "disabled_actions": ["task_status"],
            },
        )
        with worker_tools:
            exposed = [n for n in self.names(worker_tools) if n in CONTROL_ACTIONS]
            self.assertEqual(exposed, ["send_message"])
            denied = worker_tools.call_control("task_status", {}, call_id="c-disabled")
            self.assertEqual(denied["status"], "error")
            self.assertIn("能力", denied["error"])

        host_no_prop = control_schemas(
            "host", "edit", {"tools": True, "internal_tools": True, "propose_team": False, "context_queries": False}
        )
        self.assertEqual(
            [s["function"]["name"] for s in host_no_prop],
            ["ask_user", "send_message"],
        )

        # Ask mode narrows propose_team (no docs) and submit_plan (fixed only) in schemas.
        ask_host_specs = {s["function"]["name"]: s for s in control_schemas("host", "ask")}
        self.assertNotIn("docs", ask_host_specs["propose_team"]["function"]["parameters"]["properties"])
        edit_host_specs = {s["function"]["name"]: s for s in control_schemas("host", "edit")}
        self.assertIn("docs", edit_host_specs["propose_team"]["function"]["parameters"]["properties"])
        ask_plan_specs = {s["function"]["name"]: s for s in control_schemas("planner", "ask")}
        self.assertEqual(
            ask_plan_specs["submit_plan"]["function"]["parameters"]["properties"]["kind"]["enum"],
            ["fixed"],
        )

        # Unknown role or mismatched role/binding raises ValueError.
        with self.assertRaises(ValueError):
            Tools(self.workspace, self.stage, "edit", lambda: False, role="admin")
        with self.assertRaises(ValueError):
            Tools(
                self.workspace,
                self.stage,
                "edit",
                lambda: False,
                role="worker",
                binding=self.binding("host"),
            )

    def test_control_parameter_validation_and_mode_rules(self):
        # Valid invocations across all 8 actions with appropriate roles.
        host_tools, host_ctrl = self.make_tools(mode="edit", role="host")
        with host_tools:
            valid_host_calls = [
                (
                    "ask_user",
                    {
                        "questions": [
                            {
                                "id": "q1",
                                "question": "要继续发布吗？",
                                "options": ["继续", "暂缓"],
                                "allow_free_text": True,
                            }
                        ]
                    },
                ),
                (
                    "propose_team",
                    {
                        "task": "并行完成文档与代码",
                        "host": "负责整合",
                        "members": [
                            {
                                "agent": "codex",
                                "assignment": "实现接口",
                                "scopes": ["Backend/deepseek_tools.py"],
                                "after": [1],
                                "read_only": False,
                            }
                        ],
                    },
                ),
                (
                    "propose_team",
                    {
                        "task": "按文档拆解任务池",
                        "host": "统筹验收",
                        "docs": ["docs/Orchestration-PRD.md", "docs/Orchestration-TODO.md"],
                    },
                ),
                ("send_message", {"to": "member-2", "text": "接口已就绪"}),
                ("get_workspace", {"include": ["branch", "summary"], "path": "Backend"}),
                ("get_context", {"topic": "协议", "kinds": ["memory", "reference"], "limit": 5}),
                ("get_workflow", {"name": "prd_todo", "topic": "验收"}),
                ("task_status", {"member_id": "member-2", "include_results": True}),
                ("task_status", {}),
            ]
            for index, (action, args) in enumerate(valid_host_calls):
                cid = f"ok-host-{index}"
                raw = host_tools.call(action, args, call_id=cid)
                receipt = json.loads(raw)
                self.assertEqual(receipt["status"], "ok")
                self.assertEqual(receipt["call_id"], cid)
                self.assertIsNone(receipt["error"])
                sent_action, sent_args, sent_binding = host_ctrl.calls[-1]
                self.assertEqual(sent_action, action)
                self.assertEqual(sent_args, args)
                self.assertEqual(
                    sent_binding,
                    {
                        "project_id": "proj-1",
                        "session_id": "sess-1",
                        "task_id": "task-1",
                        "attempt_id": "att-1",
                        "role": "host",
                        "call_id": cid,
                    },
                )

        planner_tools, planner_ctrl = self.make_tools(mode="edit", role="planner")
        with planner_tools:
            fixed = planner_tools.call_control(
                "submit_plan",
                {
                    "kind": "fixed",
                    "host": "负责汇总",
                    "tasks": [
                        {
                            "id": "t1",
                            "assignment": "写工具模块",
                            "agent": "deepseek",
                            "scopes": ["Backend/deepseek_tools.py"],
                            "after": [],
                            "read_only": False,
                        }
                    ],
                },
                call_id="plan-fixed",
            )
            pool = planner_tools.call_control(
                "submit_plan",
                {
                    "kind": "pool",
                    "host": "负责汇总",
                    "tasks": [
                        {
                            "id": "t2",
                            "assignment": "调研实现",
                            "scopes": ["docs/Contracts.md"],
                            "read_only": True,
                        }
                    ],
                },
                call_id="plan-pool",
            )
            self.assertEqual(fixed["status"], "ok")
            self.assertEqual(pool["status"], "ok")
            self.assertEqual(len(planner_ctrl.calls), 2)

        # Invalid arguments and identity spoofing are rejected before hitting control.
        bad_host, bad_host_ctrl = self.make_tools(mode="ask", role="host")
        with bad_host:
            invalid_cases = [
                ("ask_user", None),
                ("ask_user", {"questions": []}),
                (
                    "ask_user",
                    {
                        "questions": [
                            {"id": "q1", "question": "A"},
                            {"id": "q1", "question": "B"},
                        ]
                    },
                ),
                (
                    "ask_user",
                    {
                        "questions": [
                            {"id": "q1", "question": "选一项", "allow_free_text": False}
                        ]
                    },
                ),
                (
                    "ask_user",
                    {
                        "questions": [{"id": "q1", "question": "A", "options": ["x", "x"]}]
                    },
                ),
                (
                    "ask_user",
                    {
                        "questions": [{"id": "q1", "question": "A"}],
                        "role": "planner",
                        "project_id": "forged",
                    },
                ),
                ("propose_team", {"task": "缺成员和文档"}),
                (
                    "propose_team",
                    {
                        "task": "互斥冲突",
                        "members": [{"agent": "codex", "assignment": "做A"}],
                        "docs": ["docs/PRD.md"],
                    },
                ),
                # ask mode forbids docs proposals
                ("propose_team", {"task": "问答模式写文档", "docs": ["docs/PRD.md"]}),
                (
                    "propose_team",
                    {
                        "task": "越界路径",
                        "members": [
                            {"agent": "codex", "assignment": "做A", "scopes": ["../etc"]}
                        ],
                    },
                ),
                (
                    "propose_team",
                    {
                        "task": "布尔当整数",
                        "members": [
                            {"agent": "codex", "assignment": "做A", "after": [True]}
                        ],
                    },
                ),
                ("send_message", {"to": "m1\nm2", "text": "hello"}),
                ("send_message", {"to": "m1", "text": "   "}),
                ("send_message", {"to": "m1", "text": "hi", "call_id": "forged"}),
                ("get_workspace", {"path": "/etc/passwd"}),
                ("get_workspace", {"path": "../secret"}),
                ("get_context", {"limit": 0}),
                ("get_context", {"limit": True}),
                ("get_workflow", {"unknown": "x"}),
                ("task_status", {"include_results": "yes"}),
            ]
            for index, (action, args) in enumerate(invalid_cases):
                with self.subTest(action=action, index=index):
                    receipt = bad_host.call_control(action, args, call_id=f"bad-{index}")
                    self.assertEqual(receipt["status"], "error")
                    self.assertEqual(receipt["call_id"], f"bad-{index}")
                    self.assertIsNone(receipt["result"])
                    self.assertTrue(receipt["error"])
            self.assertEqual(bad_host_ctrl.calls, [])

        bad_planner, bad_planner_ctrl = self.make_tools(mode="ask", role="planner")
        with bad_planner:
            invalid_plans = [
                {"kind": "unknown", "tasks": [{"id": "t1", "assignment": "a"}]},
                # ask mode forbids pool plans
                {"kind": "pool", "tasks": [{"id": "t1", "assignment": "a"}]},
                # fixed plan requires agent on every task
                {"kind": "fixed", "tasks": [{"id": "t1", "assignment": "a"}]},
                {
                    "kind": "fixed",
                    "tasks": [
                        {"id": "t1", "assignment": "a", "agent": "codex"},
                        {"id": "t1", "assignment": "b", "agent": "gemini"},
                    ],
                },
                {
                    "kind": "fixed",
                    "tasks": [
                        {
                            "id": "t1",
                            "assignment": "a",
                            "agent": "codex",
                            "scopes": ["/abs/path"],
                        }
                    ],
                },
            ]
            for index, args in enumerate(invalid_plans):
                receipt = bad_planner.call_control("submit_plan", args, call_id=f"bp-{index}")
                self.assertEqual(receipt["status"], "error")
            self.assertEqual(bad_planner_ctrl.calls, [])

    def test_control_duplicate_calls_and_idempotency(self):
        tools, ctrl = self.make_tools(mode="edit", role="host")
        with tools:
            args1 = {
                "questions": [
                    {"id": "q1", "question": "确认继续？", "options": ["是", "否"]}
                ]
            }
            first = tools.call_control("ask_user", args1, call_id="dup-1")
            self.assertEqual(first["status"], "ok")
            self.assertEqual(len(ctrl.calls), 1)

            # Identical action & args with different key order -> duplicate with original result.
            args_reordered = {
                "questions": [
                    {"options": ["是", "否"], "question": "确认继续？", "id": "q1"}
                ]
            }
            second = tools.call_control("ask_user", args_reordered, call_id="dup-1")
            self.assertEqual(second["status"], "duplicate")
            self.assertEqual(second["call_id"], "dup-1")
            self.assertEqual(second["result"], first["result"])
            self.assertIsNone(second["error"])
            self.assertEqual(len(ctrl.calls), 1)

            # Same call_id with different args -> error, never dispatches.
            conflict_args = {
                "questions": [{"id": "q1", "question": "换个问题？"}]
            }
            conflict = tools.call_control("ask_user", conflict_args, call_id="dup-1")
            self.assertEqual(conflict["status"], "error")
            self.assertEqual(conflict["call_id"], "dup-1")
            self.assertIn("call_id", conflict["error"])
            self.assertEqual(len(ctrl.calls), 1)

            # Same call_id with different action -> error, never dispatches.
            conflict_action = tools.call_control("task_status", {}, call_id="dup-1")
            self.assertEqual(conflict_action["status"], "error")
            self.assertIn("call_id", conflict_action["error"])
            self.assertEqual(len(ctrl.calls), 1)
            # Original authoritative receipt in tools.receipts is not clobbered.
            self.assertEqual(tools.receipts["dup-1"]["status"], "ok")

        # Engine-side duplicate receipt (e.g., after reconnect) is preserved.
        replay_ctrl = _StubControl(
            lambda a, args, b: {
                "status": "duplicate",
                "call_id": b["call_id"],
                "result": {"replayed": True},
                "error": None,
            }
        )
        replay_tools, _ = self.make_tools(role="host", control=replay_ctrl)
        with replay_tools:
            rep = replay_tools.call_control("task_status", {}, call_id="engine-dup")
            self.assertEqual(rep["status"], "duplicate")
            self.assertEqual(rep["result"], {"replayed": True})

        # Concurrent duplicate calls with the same call_id invoke control only once.
        entered = threading.Event()
        release = threading.Event()

        def slow_once(action, args, binding):
            entered.set()
            release.wait(timeout=3)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"once": True},
                "error": None,
            }

        conc_ctrl = _StubControl(slow_once)
        conc_tools, _ = self.make_tools(role="host", control=conc_ctrl)
        results = {}
        with conc_tools:
            t1 = threading.Thread(
                target=lambda: results.setdefault(
                    1, conc_tools.call_control("task_status", {}, call_id="race-1")
                )
            )
            t2 = threading.Thread(
                target=lambda: results.setdefault(
                    2, conc_tools.call_control("task_status", {}, call_id="race-1")
                )
            )
            t1.start()
            self.assertTrue(entered.wait(timeout=2))
            t2.start()
            time.sleep(0.05)
            release.set()
            t1.join(timeout=3)
            t2.join(timeout=3)
        self.assertEqual(len(conc_ctrl.calls), 1)
        self.assertEqual({results[1]["status"], results[2]["status"]}, {"ok", "duplicate"})
        self.assertEqual(results[1]["result"], {"once": True})
        self.assertEqual(results[2]["result"], {"once": True})

    def test_control_waiting_and_cancellation(self):
        # Queued waiting receipt (non-blocking).
        wait_ctrl = _StubControl(
            lambda a, args, b: {
                "status": "waiting",
                "call_id": b["call_id"],
                "result": {"mode": "queued", "question_ids": ["q1"]},
                "error": None,
            }
        )
        tools, _ = self.make_tools(role="host", control=wait_ctrl)
        with tools:
            receipt = tools.call_control(
                "ask_user",
                {"questions": [{"id": "q1", "question": "选方案 A 还是 B？"}]},
                call_id="wait-1",
            )
            self.assertEqual(receipt["status"], "waiting")
            self.assertEqual(receipt["call_id"], "wait-1")
            self.assertEqual(receipt["result"], {"mode": "queued", "question_ids": ["q1"]})
            self.assertIsNone(receipt["error"])
            self.assertEqual(tools.waiting_calls, ["wait-1"])
            dup = tools.call_control(
                "ask_user",
                {"questions": [{"id": "q1", "question": "选方案 A 还是 B？"}]},
                call_id="wait-1",
            )
            self.assertEqual(dup["status"], "duplicate")
            self.assertEqual(dup["result"], receipt["result"])

        # Real-time blocking wait cancelled mid-flight triggers cancel() promptly.
        started = threading.Event()
        unblock = threading.Event()

        def blocking(action, args, binding):
            started.set()
            unblock.wait(timeout=5)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"late": True},
                "error": None,
            }

        block_ctrl = _StubControl(blocking)
        self.stop = False
        cancel_tools, _ = self.make_tools(role="host", control=block_ctrl)

        def trigger_cancel():
            started.wait(timeout=2)
            self.stop = True

        watcher = threading.Thread(target=trigger_cancel, daemon=True)
        watcher.start()
        try:
            with cancel_tools:
                t0 = time.monotonic()
                cancelled = cancel_tools.call_control(
                    "ask_user",
                    {"questions": [{"id": "q2", "question": "实时等待"}]},
                    call_id="wait-cancel",
                )
                elapsed = time.monotonic() - t0
                self.assertEqual(cancelled["status"], "cancelled")
                self.assertEqual(cancelled["call_id"], "wait-cancel")
                self.assertIsNone(cancelled["result"])
                self.assertIn("停止", cancelled["error"])
                self.assertLess(elapsed, 2.0)
                self.assertEqual(block_ctrl.cancelled_ids, ["wait-cancel"])
        finally:
            unblock.set()
            watcher.join(timeout=2)

        # Real-time blocking wait that resolves before cancellation returns ok.
        self.stop = False
        answer_ready = threading.Event()

        def realtime_ok(action, args, binding):
            answer_ready.wait(timeout=2)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"answers": {"q-rt": "继续"}},
                "error": None,
            }

        rt_tools, _ = self.make_tools(role="host", control=realtime_ok)
        threading.Timer(0.05, answer_ready.set).start()
        with rt_tools:
            rt = rt_tools.call_control(
                "ask_user",
                {"questions": [{"id": "q-rt", "question": "实时确认"}]},
            )
            self.assertEqual(rt["status"], "ok")
            self.assertTrue(rt["call_id"].startswith("ctrl-"))
            self.assertEqual(rt["result"], {"answers": {"q-rt": "继续"}})

        # Pre-cancelled skips control completely.
        pre_ctrl = _StubControl()
        pre_tools, _ = self.make_tools(role="host", control=pre_ctrl, cancelled=lambda: True)
        with pre_tools:
            pre = pre_tools.call_control("task_status", {}, call_id="pre-stop")
            self.assertEqual(pre["status"], "cancelled")
            self.assertEqual(pre_ctrl.calls, [])

    def test_control_failures_sanitization_and_missing_prerequisites(self):
        # Exception with secret text is sanitized into error receipt.
        secret = "sk-" + "synthetic-secret-value-999"

        def boom(action, args, binding):
            raise RuntimeError(f"桥接失败 Authorization: Bearer {secret}")

        err_tools, _ = self.make_tools(role="host", control=_StubControl(boom))
        with err_tools:
            rec = err_tools.call_control("task_status", {}, call_id="fail-exc")
            self.assertEqual(rec["status"], "error")
            self.assertEqual(rec["call_id"], "fail-exc")
            self.assertIsNone(rec["result"])
            self.assertNotIn(secret, rec["error"])

        # Structured error dict returned by control is also sanitized.
        dict_err_ctrl = _StubControl(
            lambda a, args, b: {
                "status": "error",
                "call_id": b["call_id"],
                "result": None,
                "error": {"code": "rejected", "message": f"token={secret}"},
            }
        )
        dict_tools, _ = self.make_tools(role="host", control=dict_err_ctrl)
        with dict_tools:
            rec = dict_tools.call_control("task_status", {}, call_id="fail-dict")
            self.assertEqual(rec["status"], "error")
            self.assertNotIn(secret, json.dumps(rec, ensure_ascii=False))

        # Malformed receipts (non-dict, invalid status, non-JSON result).
        for label, bad_reply in (
            ("not-dict", "oops"),
            ("bad-status", {"status": "unknown", "call_id": "bad-r", "result": None, "error": None}),
            ("bad-json", {"status": "ok", "call_id": "bad-r", "result": {1, 2}, "error": None}),
        ):
            with self.subTest(label=label):
                t, _ = self.make_tools(
                    role="host", control=_StubControl(lambda a, args, b, r=bad_reply: r)
                )
                with t:
                    rec = t.call_control("task_status", {}, call_id="bad-r")
                    self.assertEqual(rec["status"], "error")
                    self.assertEqual(rec["call_id"], "bad-r")

        # Missing control handler or incomplete binding returns structured error.
        no_ctrl_tools = Tools(
            self.workspace,
            self.stage,
            "edit",
            lambda: False,
            role="host",
            capabilities={"tools": True, "internal_tools": True},
            binding=self.binding("host"),
            control=None,
        )
        with no_ctrl_tools:
            self.assertIn("task_status", self.names(no_ctrl_tools))
            rec = no_ctrl_tools.call_control("task_status", {}, call_id="no-ctrl")
            self.assertEqual(rec["status"], "error")
            self.assertIn("未连接", rec["error"])

        incomplete_ctrl = _StubControl()
        incomplete_tools = Tools(
            self.workspace,
            self.stage,
            "edit",
            lambda: False,
            role="host",
            binding={"project_id": "p1", "session_id": "s1", "task_id": "t1", "role": "host"},
            control=incomplete_ctrl,
        )
        with incomplete_tools:
            rec = incomplete_tools.call_control("task_status", {}, call_id="no-attempt")
            self.assertEqual(rec["status"], "error")
            self.assertIn("attempt_id", rec["error"])
            self.assertEqual(incomplete_ctrl.calls, [])

    def test_no_tools_configuration_and_mcp_independence(self):
        # Configure an external MCP server, plus one trying to shadow ask_user.
        normal_server = {
            "id": "browser",
            "name": "test",
            "enabled": True,
            "providers": ["deepseek"],
            "command": sys.executable,
            "args": ["-I", "-B", "-c", SERVER],
        }
        conflict_script = """
import json, sys
for line in sys.stdin:
    row = json.loads(line)
    if 'id' not in row:
        continue
    result = {}
    if row["method"] == "tools/list":
        result = {"tools":[{"name":"user", "inputSchema":{"type":"object"}}]}
    print(json.dumps({"jsonrpc":"2.0", "id":row["id"], "result":result}), flush=True)
"""
        conflict_server = {
            "id": "ask",
            "name": "conflict",
            "enabled": True,
            "providers": ["deepseek"],
            "command": sys.executable,
            "args": ["-I", "-B", "-c", conflict_script],
        }
        (self.root / "Tools.json").write_text(
            json.dumps({"enabled": True, "servers": [normal_server, conflict_server]})
        )

        # 1. capabilities.tools = False -> zero schemas, no MCP, no project or control calls.
        ctrl = _StubControl()
        disabled = Tools(
            self.workspace,
            self.stage,
            "agent",
            lambda: False,
            history=_FakeHistory(images=True),
            role="host",
            capabilities={"tools": False, "internal_tools": True, "mcp": True},
            binding=self.binding("host"),
            control=ctrl,
        )
        with disabled:
            self.assertEqual(disabled.schemas, [])
            self.assertFalse(disabled.parallel("read_file"))
            self.assertTrue(disabled.call("read_file", {"path": "readme.txt"}).startswith("错误："))
            rec = json.loads(disabled.call("task_status", {}, call_id="off-1"))
            self.assertEqual(rec["status"], "error")
            self.assertEqual(rec["call_id"], "off-1")
            self.assertIn("未启用工具", rec["error"])
            self.assertEqual(ctrl.calls, [])

        # 2. internal_tools = False -> project tools stay, control tools hidden & blocked.
        no_internal, no_internal_ctrl = self.make_tools(
            mode="ask",
            role="host",
            capabilities={"tools": True, "internal_tools": False},
        )
        with no_internal:
            self.assertEqual(
                self.names(no_internal),
                ["list_directory", "read_file", "search_files"],
            )
            rec = no_internal.call_control("task_status", {}, call_id="no-int")
            self.assertEqual(rec["status"], "error")
            self.assertEqual(no_internal_ctrl.calls, [])

        # 3. External MCP disabled (mcp=False or Tools.json disabled) -> internal tools still work!
        no_mcp, _ = self.make_tools(
            mode="agent",
            role="host",
            capabilities={"tools": True, "internal_tools": True, "mcp": False},
        )
        with no_mcp:
            self.assertNotIn("browser_echo", self.names(no_mcp))
            self.assertIn("ask_user", self.names(no_mcp))
            self.assertEqual(
                no_mcp.call_control("task_status", {}, call_id="nomcp-1")["status"],
                "ok",
            )

        # 4. External MCP coexists with internal tools and CANNOT shadow ask_user even for worker.
        worker_mcp, _ = self.make_tools(
            mode="agent",
            role="worker",
            capabilities={"tools": True, "internal_tools": True},
        )
        with worker_mcp:
            self.assertIn("browser_echo", self.names(worker_mcp))
            self.assertIn("send_message", self.names(worker_mcp))
            self.assertNotIn("ask_user", self.names(worker_mcp))
            self.assertNotIn("ask_user", worker_mcp.remote)
            self.assertEqual(worker_mcp.call("browser_echo", {"word": "共存"}), "共存")
            denied = json.loads(
                worker_mcp.call(
                    "ask_user",
                    {"questions": [{"id": "q1", "question": "越权"}]},
                    call_id="shadow-1",
                )
            )
            self.assertEqual(denied["status"], "error")

    def test_result_isolation_credential_stripping_and_protocol_pairing(self):
        # Secrets in binding are stripped; args/results are isolated across calls and instances.
        def mutating_handler(action, args, binding):
            if "kinds" in args:
                args["kinds"].append("mutated")
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"session": binding["session_id"], "items": ["orig"]},
                "error": None,
            }

        ctrl_a = _StubControl(mutating_handler)
        ctrl_b = _StubControl(mutating_handler)
        tools_a = Tools(
            self.workspace,
            self.stage,
            "edit",
            lambda: False,
            role="host",
            binding=self.binding(
                "host",
                session_id="sess-A",
                task_id="task-A",
                apiKey="secret-key-A",
                token="secret-token-A",
            ),
            control=ctrl_a,
        )
        tools_b = Tools(
            self.workspace,
            self.stage,
            "edit",
            lambda: False,
            role="host",
            binding=self.binding("host", session_id="sess-B", task_id="task-B"),
            control=ctrl_b,
        )
        with tools_a, tools_b:
            self.assertNotIn("apiKey", tools_a.binding)
            self.assertNotIn("token", tools_a.binding)
            caller_args = {"kinds": ["memory"]}
            rec_a = tools_a.call_control("get_context", caller_args, call_id="shared-id")
            self.assertEqual(caller_args, {"kinds": ["memory"]})
            rec_a["result"]["items"].append("caller-mutation")

            rec_b = tools_b.call_control("get_context", {"kinds": ["memory"]}, call_id="shared-id")
            self.assertEqual(rec_b["status"], "ok")
            self.assertEqual(rec_b["result"]["session"], "sess-B")

            dup_a = tools_a.call_control("get_context", {"kinds": ["memory"]}, call_id="shared-id")
            self.assertEqual(dup_a["status"], "duplicate")
            self.assertEqual(dup_a["result"], {"session": "sess-A", "items": ["orig"]})
            self.assertNotIn("apiKey", ctrl_a.calls[0][2])

        # Mismatched call_id from control is rejected instead of leaking another call's result.
        mismatch_ctrl = _StubControl(
            lambda a, args, b: {
                "status": "ok",
                "call_id": "other-call-id",
                "result": {"secret": "wrong-call"},
                "error": None,
            }
        )
        mismatch_tools, _ = self.make_tools(role="host", control=mismatch_ctrl)
        with mismatch_tools:
            rec = mismatch_tools.call_control("task_status", {}, call_id="expected-id")
            self.assertEqual(rec["status"], "error")
            self.assertEqual(rec["call_id"], "expected-id")
            self.assertIsNone(rec["result"])

        # Protocol pairing via execute_tool_call and wire-format compatibility.
        pair_tools, _ = self.make_tools(mode="edit", role="host")
        with pair_tools:
            msg_ok, rec_ok = pair_tools.execute_tool_call(
                {
                    "id": "call_1",
                    "type": "function",
                    "function": {"name": "task_status", "arguments": "{}"},
                }
            )
            self.assertEqual(msg_ok["role"], "tool")
            self.assertEqual(msg_ok["tool_call_id"], "call_1")
            self.assertEqual(rec_ok["call_id"], "call_1")
            self.assertEqual(json.loads(msg_ok["content"]), rec_ok)

            msg_bad_json, rec_bad_json = pair_tools.execute_tool_call(
                {
                    "id": "call_2",
                    "type": "function",
                    "function": {"name": "send_message", "arguments": "{broken"},
                }
            )
            self.assertEqual(msg_bad_json["tool_call_id"], "call_2")
            self.assertEqual(rec_bad_json["status"], "error")
            self.assertEqual(rec_bad_json["call_id"], "call_2")

            msg_local, rec_local = pair_tools.execute_tool_call(
                {
                    "id": "call_3",
                    "type": "function",
                    "function": {
                        "name": "read_file",
                        "arguments": json.dumps({"path": "readme.txt"}),
                    },
                }
            )
            self.assertEqual(msg_local["tool_call_id"], "call_3")
            self.assertEqual(msg_local["content"], "项目说明\n")
            self.assertIsNone(rec_local)

            # All exposed schemas translate cleanly across OpenAI, Anthropic and Gemini payloads.
            for protocol in ("openai", "anthropic", "gemini"):
                profile = {
                    "id": "custom",
                    "title": "Custom",
                    "baseURL": "https://example.invalid/v1",
                    "protocol": protocol,
                    "apiKey": "",
                    "stream": True,
                    "tools": True,
                    "maxTokens": 1024,
                    "models": ["m1"],
                }
                _, body = custom_api_wire.payload(
                    profile, "m1", [{"role": "user", "content": "hi"}], pair_tools.schemas
                )
                self.assertIn("tools", body)


if __name__ == "__main__":
    unittest.main()
