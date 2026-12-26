"""Exercise Claude's per-turn tool registry and process lifetime without an SSH host."""

import json
import sys
import tempfile
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import engine
import frames
import macbook_exec
import mcp_hub


class BridgeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.project = root / "示例 项目"
        self.project.mkdir()
        self.store = root / "store"
        self.service = engine.Engine(self.store, object(), lambda _: None)
        self.addCleanup(self.service.shutdown)
        self.turn = engine.new_turn(
            dict(
                jid=uuid.uuid4().hex,
                sid=uuid.uuid4().hex,
                project=str(self.project),
                prompt="测试",
                mode="agent",
            ),
            self.store,
        )
        self.stage = self.service.stage(self.turn)
        self.stage.mkdir()
        self.settings()

    def settings(self, **kwargs):
        profile = {"servers": [], "enabled": True, **kwargs}
        (self.store / "Tools.json").write_text(json.dumps(profile))

    def test_old_profile_default_and_switches(self):
        self.assertEqual(mcp_hub.settings(self.store, "claude"), ([], True))
        for provider in ("codex", "agy", "grok"):
            self.assertEqual(mcp_hub.settings(self.store, provider), ([], False))
        for disabled in (
            {"enabled": False},
            {"macbookCommands": False},
            {"macbookCommands": "false"},
            {"servers": [None]},
        ):
            self.settings(**disabled)
            self.assertEqual(mcp_hub.settings(self.store, "claude"), ([], False))

    def test_only_new_or_resumed_enabled_claude_development_turns(self):
        for fields, enabled in (
            ({}, True),
            ({"mode": "ask"}, False),
            ({"mode": "edit"}, False),
            ({"provider": "codex"}, False),
            ({"_attempted": True, "_mcp": True}, False),
            ({"_attempted": True, "_mcp": True, "_macbookCommands": True}, True),
        ):
            with self.subTest(fields=fields), patch.object(
                engine.mcp_tunnel, "Tunnel"
            ), patch.object(self.service, "_run") as run:
                self.service.run({**self.turn, **fields})
                self.assertEqual(run.call_args.args[1] is not None, enabled)
                self.assertFalse(self.service.macbook)

    def test_switched_off_does_not_disable_other_tools(self):
        server = dict(
            id="demo",
            name="demo",
            enabled=True,
            providers=["claude"],
            command="demo",
            args=[],
        )
        self.settings(macbookCommands=False, servers=[server])
        self.assertEqual(mcp_hub.settings(self.store, "claude"), ([server], False))

    def test_cancel_and_shutdown_interrupt_running_command(self):
        for action in ("cancel", "shutdown"):
            with self.subTest(action=action), ThreadPoolExecutor(1) as pool:
                t = self.turn
                jid = t["jid"]
                marker = self.project / action
                (self.stage / "stop").unlink(missing_ok=True)
                self.service.turns[jid] = t
                runner = macbook_exec.Executor(object(), t, self.stage)
                self.service.macbook[jid] = runner
                try:
                    with mcp_hub.Session(
                        [], builtin=(runner, macbook_exec.TOOL)
                    ) as hub:

                        def rpc(method, **params):
                            return hub.respond(
                                {"id": 1, "method": method, "params": params}
                            )["result"]

                        self.assertEqual(
                            rpc("tools/list")["tools"], [macbook_exec.TOOL]
                        )
                        running = pool.submit(
                            rpc,
                            "tools/call",
                            name="macbook_exec",
                            arguments={
                                "command": f"trap 'exit 0' TERM; touch {action}; sleep 12; echo should_not_finish",
                                "target": "project",
                            },
                        )
                        deadline = time.monotonic() + 3
                        while not marker.exists() and time.monotonic() < deadline:
                            time.sleep(0.02)
                        self.assertTrue(marker.exists())
                        if action == "cancel":
                            self.service.command({"op": "cancel", "jid": jid})
                        else:
                            self.service.shutdown()
                        result = running.result(timeout=3)
                        self.assertTrue(result["isError"])
                        self.assertIn("已停止", result["content"][0]["text"])
                        self.assertNotIn(
                            "should_not_finish", result["content"][0]["text"]
                        )
                        self.assertFalse(self.service.macbook)
                        self.assertTrue(
                            runner.call(
                                "macbook_exec", {"command": "true", "target": "project"}
                            )["isError"]
                        )
                finally:
                    runner.close()

    def test_successful_command_retains_full_output_and_exact_command(self):
        name = "mcp__liny__macbook_exec"
        command = "echo /workspace/test" + "a" * 900
        output = "MacBook · 本轮副本 · 退出码 0\n" + "中" * 5000
        for role, block in (
            (
                "assistant",
                dict(
                    type="tool_use",
                    id="cmd",
                    name=name,
                    input={"command": command, "target": "project", "cwd": "中文 目录"},
                ),
            ),
            (
                "user",
                dict(
                    type="tool_result",
                    tool_use_id="cmd",
                    content=[dict(type="text", text=output)],
                ),
            ),
        ):
            frames.reduce_frame(
                self.turn, dict(type=role, message=dict(content=[block])), self.stage
            )
        step = self.turn["blocks"][0]
        self.assertEqual(step["body"], command)
        self.assertEqual(step["commandTarget"], "project")
        self.assertEqual(step["commandDirectory"], "中文 目录")
        self.assertIn("退出码 0", step["detail"])
        self.assertEqual(
            (self.stage / "ToolOutput" / (step["outputID"] + ".txt")).read_text(),
            output,
        )
