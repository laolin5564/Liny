"""Exercise DeepSeek's tool boundary offline with a disposable Liny store."""

import json
import os
import stat
import sys
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from deepseek_tools import Tools, environment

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


if __name__ == "__main__":
    unittest.main()
