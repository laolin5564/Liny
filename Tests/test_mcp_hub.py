"""Offline, task-scoped MCP tests using synthetic stdio servers and Unix sockets."""

import json
import subprocess
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_hub as hub

BACKEND = Path(hub.__file__).resolve().parent
CLIENT = """
import sys
sys.path.insert(0, sys.argv[1])
import mcp_client
sys.exit(mcp_client.main(sys.argv[2:]))
"""

SERVER = r"""
import json, os, sys, time

def emit(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields), ensure_ascii=False), flush=True)

mode = sys.argv[1]
if mode == "exit":
    sys.exit(1)

initialized = False
calls = pages = 0
for line in sys.stdin:
    row = json.loads(line)
    assert row["jsonrpc"] == "2.0"
    method, params = row["method"], row["params"]
    if method == "notifications/initialized":
        assert "id" not in row and not initialized
        initialized = True
        continue
    ident = row["id"]
    if method == "initialize":
        assert params["clientInfo"]["name"] == "liny"
        # Startup noise, unrelated IDs and server requests must not eat our reply.
        print("synthetic startup banner")
        emit(id="unrelated", result={})
        emit(id="check", method="ping")
        assert json.loads(next(sys.stdin))["result"] == {}
        emit(id="unsupported", method="sampling/createMessage")
        assert json.loads(next(sys.stdin))["error"]["code"] == -32601
        result = dict(protocolVersion=params["protocolVersion"], capabilities={"tools": {}},
                      serverInfo=dict(name="fixture", version="1"))
    elif method == "tools/list":
        assert initialized
        pages += 1
        if mode == "empty":
            emit(id=ident, result={"tools": []})
            continue
        if pages == 1:
            assert params == {}
            names = ["echo", "agent", "analyze"]
            if mode == "snapshot":
                names = ["browser_navigate", "browser_snapshot"]
        else:
            assert pages == 2 and params == {"cursor": "page-2"}
            names = ["permissions", "查看/名字很长" + "x" * 60]
            if mode == "no-permissions":
                names.remove("permissions")
        tools = [dict(name=n, description=mode, inputSchema={"type": "object"}) for n in names]
        # A repeated cursor ends pagination rather than looping indefinitely.
        result = dict(tools=[None, {}, *tools], nextCursor="page-2")
    elif method == "tools/call":
        assert initialized and pages == 2
        calls += 1
        name, args = params["name"], params["arguments"]
        if args.get("fail") == "rpc":
            emit(id=ident, error={"code": -32603, "message": "private diagnostic"})
            continue
        if args.get("fail") == "exit":
            sys.exit(1)
        if name == "browser_navigate":
            text = "[Snapshot](.playwright-mcp/page.yml)"
        elif name == "permissions":
            text = "Screen Recording: [ok] Granted\nAccessibility: "
            text += "Denied" if mode == "denied" else "Granted"
            if mode == "partial":
                text = "Screen Recording: [x] Not Granted\nAccessibility: Unknown"
            elif mode == "no-result":
                text = ""
            elif mode in ("failed-check", "missing-required"):
                if mode == "missing-required":
                    text = ("macOS Permissions Status:\n\nScreen Recording: [err] Not Granted\n"
                            "Accessibility: [warn] Not Granted (Optional)\n")
                emit(id=ident, result=dict(isError=True, content=[dict(type="text", text=text)]))
                continue
        else:
            text = json.dumps(dict(pid=os.getpid(), number=calls, name=name, args=args, mode=mode),
                              ensure_ascii=False)
        result = dict(isError=args.get("fail") == "tool", content=[dict(type="text", text=text)])
    else:
        sys.exit(2)
    emit(id=ident, result=result)
if mode == "stubborn":
    time.sleep(10)
"""


class HubTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="liny-mcp-test-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.server = self.root / "模拟 工具.py"
        self.server.write_text(SERVER, encoding="utf-8")
        self.profile = self.root / "Tools.json"

    def config(self, key="custom", mode="sample", **overrides):
        return {
            "id": key,
            "name": "自定义 Demo",
            "command": sys.executable,
            "args": ["-I", "-B", str(self.server), mode],
            "providers": ["agy", "claude"],
            "enabled": True,
            **overrides,
        }

    def save(self, *servers, enabled=True):
        self.profile.write_text(json.dumps(dict(enabled=enabled, servers=servers)))

    def cli(self, path, *args, stdin="", status=0):
        proc = subprocess.run(
            [sys.executable, "-I", "-B", "-c", CLIENT, str(BACKEND), path, *args],
            input=stdin,
            text=True,
            capture_output=True,
            cwd=self.root,
            timeout=8,
        )
        self.assertEqual(proc.returncode, status, proc.stderr)
        self.assertNotIn("private diagnostic", proc.stdout + proc.stderr)
        return [json.loads(line) for line in proc.stdout.splitlines()]

    def call(self, path, name, args=None, status=0):
        params = [] if args is None else [json.dumps(args, ensure_ascii=False)]
        (result,) = self.cli(path, "call", name, *params, status=status)
        return result

    @staticmethod
    def content(result):
        return json.loads(result["content"][0]["text"])

    def test_switches_providers_duplicates_and_invalid_registry(self):
        self.assertEqual(hub.services(self.root, "agy"), [])
        self.profile.write_text("{")
        self.assertEqual(hub.services(self.root), [])
        first = self.config()
        second = self.config("second", providers=["codex"])
        off = self.config("off", enabled=False)
        self.save(first, second, off, enabled=False)
        self.assertEqual(hub.services(self.root, "agy"), [])
        self.assertEqual(hub.services(self.root), [first, second, off])
        for invalid in (
            self.config(mode="duplicate"),
            None,
            self.config("bad-command", command=" "),
            self.config("bad-args", args=["a\0b"]),
            self.config("bad-providers", providers="agy"),
            self.config("bad-enabled", enabled="true"),
        ):
            self.save(first, invalid, second)
            self.assertEqual(hub.services(self.root, "agy"), [])
        self.save(first, second, off)
        self.assertEqual(hub.services(self.root, "agy"), [first])
        self.assertEqual(hub.services(self.root, "claude"), [first])
        self.assertEqual(hub.services(self.root, "codex"), [second])
        self.assertEqual(hub.services(self.root, "grok"), [])
        self.assertEqual(hub.services(self.root), [first, second, off])

    def test_check_paginates_even_when_disabled_and_reports_bad_commands(self):
        self.save(
            self.config(enabled=False),
            self.config("empty", "empty"),
            self.config("bad", command=str(self.root / "absent")),
            enabled=False,
        )
        info = hub.check(self.root, "custom")
        self.assertTrue(info["ok"], info)
        self.assertEqual(info["names"], sorted(set(info["names"])))
        self.assertIn(hub._alias(self.config(), "agent"), info["names"])
        self.assertIn(hub._alias(self.config(), "permissions"), info["names"])
        for key in ("missing", "empty", "bad"):
            with self.subTest(key=key):
                self.assertFalse(hub.check(self.root, key)["ok"])

    def test_desktop_check_uses_only_fixture_permissions(self):
        for mode, granted in (("sample", True), ("denied", False)):
            self.save(self.config("desktop", mode))
            info = hub.check(self.root, "desktop")
            self.assertEqual(info["ok"], granted)
            self.assertIn("desktop_permissions", info["names"])
            self.assertNotIn("desktop_agent", info["names"])
            self.assertNotIn("desktop_analyze", info["names"])

    def test_desktop_permissions_are_distinct_from_service_availability(self):
        for mode, message in (
            ("no-permissions", "未提供权限检查"),
            ("partial", "屏幕录制未授权，辅助功能未确认"),
            ("no-result", "未返回权限结果"),
            ("failed-check", "权限检查失败"),
            ("missing-required", "屏幕录制未授权，辅助功能未授权"),
        ):
            with self.subTest(mode=mode):
                self.save(self.config("desktop", mode))
                info = hub.check(self.root, "desktop")
                self.assertFalse(info["ok"])
                self.assertIn("desktop_echo", info["names"])
                self.assertIn(message, info["message"])

    def test_desktop_check_compares_vision_without_requesting_capture(self):
        helper = self.root / "LinyVision"
        helper.touch()
        self.save(self.config("desktop"))
        with patch.object(hub, "VISION", helper), patch.object(
            hub.subprocess, "run"
        ) as probe:
            for payload, expected, message in (
                (
                    b'{"screenRecording":true,"accessibility":true}',
                    True,
                    "辅助功能已授权",
                ),
                (
                    b'{"screenRecording":false,"accessibility":true}',
                    False,
                    "检测结果不一致",
                ),
                (
                    b'{"screenRecording":true,"accessibility":"true"}',
                    False,
                    "辅助功能未确认",
                ),
                (b"invalid", False, "未返回权限结果"),
            ):
                with self.subTest(payload=payload):
                    probe.return_value.stdout = payload
                    info = hub.check(self.root, "desktop")
                    self.assertEqual(info["ok"], expected, info)
                    self.assertIn("desktop_read_screen", info["names"])
                    self.assertIn("桌面服务 屏幕录制已授权", info["message"])
                    self.assertIn(message, info["message"].split("\n", 1)[1])
                    self.assertEqual(
                        probe.call_args.args, ([str(helper), "--preflight"],)
                    )
                    self.assertEqual(
                        probe.call_args.kwargs["stdin"], subprocess.DEVNULL
                    )
            probe.side_effect = subprocess.TimeoutExpired([str(helper)], 5)
            failed = hub.check(self.root, "desktop")
            self.assertFalse(failed["ok"])
            self.assertIn("未返回权限结果", failed["message"])

    def test_first_list_changed_during_discovery_refreshes_one_time(self):
        server = hub.Server({"id": "browser", "name": "示例"}, ".")
        session = hub.Session([server.config])
        session.clients = [server]
        pages = []

        def fake_list():
            pages.append(None)
            server.listed_revision = server.revision
            if len(pages) == 1:
                server.revision += 1
                return [{"name": "old"}]
            return [{"name": "new"}]

        with patch.object(server, "start", side_effect=fake_list):
            for index in (1, 2):
                reply = session.respond({"method": "tools/list", "id": index})
                self.assertEqual([row["name"] for row in reply["result"]["tools"]], ["browser_new"])
        self.assertEqual(len(pages), 2)

    def test_aliases_are_unique_and_restore_original_tool_names(self):
        services = [self.config("a", "first"), self.config("b", "second")]
        with hub.Session(services) as session:
            tools = self.cli(session.path, "list")[0]["tools"]
            names = [t["name"] for t in tools]
            self.assertEqual(names, sorted(set(names)))
            self.assertEqual(len(names), 10)
            for tool in tools:
                self.assertRegex(tool["name"], r"^[a-zA-Z0-9_-]{1,48}$")
                self.assertEqual(tool["inputSchema"], {"type": "object"})
            for mode in ("first", "second"):
                selected = next(
                    t["name"]
                    for t in tools
                    if t["description"] == mode and t["name"].endswith("_echo")
                )
                answer = self.content(self.call(session.path, selected))
                self.assertEqual((answer["mode"], answer["name"]), (mode, "echo"))
            long_name = next(n for n in names if "xxxxx" in n)
            answer = self.content(self.call(session.path, long_name))
            self.assertEqual(answer["name"], "查看/名字很长" + "x" * 60)

    def test_stdio_handshake_notifications_chunks_and_single_call_share_one_session(
        self,
    ):
        def request(i, method, **params):
            return (
                json.dumps(dict(jsonrpc="2.0", id=i, method=method, params=params))
                + "\n"
            )

        with hub.Session([self.config("browser")]) as session:
            hello = request("init", "initialize", protocolVersion=hub.VERSION)
            hello += '{"jsonrpc":"2.0","method":"notifications/initialized"}\n'
            hello += request(0, "ping") + request(1, "unsupported")
            init, ping, unsupported = self.cli(session.path, stdin=hello)
            self.assertEqual(init["result"]["protocolVersion"], hub.VERSION)
            self.assertEqual(ping["result"], {})
            self.assertEqual(unsupported["error"]["code"], -32601)
            self.assertIsNone(session.clients[0].process)
            args = {"text": "跨缓冲区\n" * 8000}
            payload = request(2, "tools/list")
            payload += request(3, "tools/call", name="browser_echo", arguments=args)
            listed, response = self.cli(session.path, stdin=payload)
            self.assertIn(
                "browser_echo", [t["name"] for t in listed["result"]["tools"]]
            )
            self.assertEqual(response["id"], 3)
            first = self.content(response["result"])
            self.assertEqual(first["args"], args)
            second = self.content(
                self.call(session.path, "browser_echo", {"text": "第二次"})
            )
            self.assertEqual((first["number"], second["number"]), (1, 2))
            self.assertEqual(first["pid"], second["pid"])

    def test_concurrent_clients_reuse_one_process_without_mixing_responses(self):
        with hub.Session([self.config("browser")]) as session:

            def echo(i):
                return self.content(self.call(session.path, "browser_echo", {"i": i}))

            with ThreadPoolExecutor(max_workers=4) as pool:
                answers = list(pool.map(echo, range(4)))
            self.assertEqual([a["args"]["i"] for a in answers], list(range(4)))
            self.assertEqual(sorted(a["number"] for a in answers), [1, 2, 3, 4])
            self.assertEqual(len({a["pid"] for a in answers}), 1)

    def test_failed_services_and_call_errors_are_isolated(self):
        configs = [
            self.config("missing", command=str(self.root / "absent")),
            self.config("dead", "exit"),
            self.config("desktop"),
            self.config("browser"),
        ]
        with hub.Session(configs) as session:
            path = session.path
            tools = self.cli(path, "list")[0]["tools"]
            self.assertEqual(len(tools), 8)
            for fail in ("rpc", "tool", "exit"):
                result = self.call(path, "desktop_echo", {"fail": fail}, status=1)
                self.assertTrue(result["isError"])
            self.assertTrue(self.call(path, "desktop_echo", status=1)["isError"])
            self.assertEqual(
                self.content(self.call(path, "browser_echo"))["name"], "echo"
            )
            for name, args in (("absent", {}), ("browser_echo", [])):
                self.assertEqual(self.call(path, name, args, status=1)["code"], -32602)
            self.assertEqual(self.cli(path, "call", "browser_echo", "{", status=1), [])
            self.assertEqual(self.cli(path, "unknown", status=2), [])

    def test_browser_navigation_inlines_snapshot_from_same_stdio_process(self):
        with hub.Session([self.config("browser", "snapshot")]) as session:
            path = session.path
            failed = self.call(path, "browser_navigate", {"fail": "tool"}, status=1)
            self.assertEqual(len(failed["content"]), 1)
            nav = self.call(
                path, "browser_navigate", {"url": "https://example.invalid"}
            )
            link, inline = nav["content"]
            self.assertIn(".playwright-mcp/page.yml", link["text"])
            snapshot = json.loads(inline["text"])
            self.assertEqual(snapshot["name"], "browser_snapshot")
            self.assertEqual(snapshot["number"], 3)
            direct = self.content(self.call(path, "browser_snapshot"))
            self.assertEqual(direct["number"], 4)
            self.assertEqual(direct["pid"], snapshot["pid"])

    def test_exit_cleans_process_socket_and_turn_directory_after_error(self):
        with self.assertRaisesRegex(RuntimeError, "test interrupted"):
            with hub.Session([self.config("browser", "stubborn")]) as session:
                path = session.path
                self.call(path, "browser_echo")
                process = session.clients[0].process
                self.assertIsNone(process.poll())
                raise RuntimeError("test interrupted")
        self.assertIsNotNone(process.poll())
        self.assertFalse(Path(path).parent.exists())
        self.assertEqual(self.cli(path, "list", status=1), [])
