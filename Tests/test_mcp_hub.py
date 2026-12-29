"""Offline, task-scoped MCP tests using synthetic stdio servers and Unix sockets."""

import itertools
import json
import subprocess
import sys
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_client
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
            if mode == "shadow":
                names = ["ask_user", "echo"]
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


def _binding(role="host", call_id="c-1", **overrides):
    """Engine-bound identity; the model never supplies these fields."""
    return {
        "project_id": "p-1",
        "session_id": "s-1",
        "task_id": "t-1",
        "attempt_id": "a-1",
        "call_id": call_id,
        "role": role,
        **overrides,
    }


class Bridge:
    """Stand-in for the unified control entry handle(action, args, binding)."""

    def __init__(self, status="ok", call_id=None, result=None, error=None):
        self.status = status
        self.call_id = call_id
        self.result = result
        self.error = error
        self.calls = []
        self.lock = threading.Lock()

    def __call__(self, action, args, binding):
        with self.lock:
            self.calls.append((action, json.loads(json.dumps(args)), dict(binding)))
        return {
            "status": self.status,
            "call_id": self.call_id or binding.get("call_id"),
            "result": self.result if self.result is not None else {"action": action},
            "error": self.error,
        }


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

    def respond(self, session, ident, method, params=None):
        return session.respond(
            {"jsonrpc": "2.0", "id": ident, "method": method, "params": params or {}}
        )

    def tool_names(self, session):
        reply = self.respond(session, 1, "tools/list")
        self.assertIn("result", reply, reply)
        return [tool["name"] for tool in reply["result"]["tools"]]

    def call_tool(self, session, name, arguments):
        reply = self.respond(
            session, 2, "tools/call", {"name": name, "arguments": arguments}
        )
        self.assertIn("result", reply, reply)
        result = reply["result"]
        return result, json.loads(result["content"][0]["text"])

    def test_internal_tools_stay_available_when_desktop_and_browser_are_off(self):
        self.save(
            self.config("desktop", providers=["codex"], enabled=False),
            self.config("browser", providers=["codex"], enabled=False),
            enabled=False,
        )
        self.assertEqual(hub.services(self.root, "codex"), [])
        bridge = Bridge()
        with hub.Session(
            [],
            internal=bridge,
            binding=_binding("host"),
            policy={"mode": "edit", "turn": "normal"},
        ) as session:
            self.assertEqual(self.tool_names(session), sorted(hub.INTERNAL_ACTIONS))
            self.assertIn("ask_user", session.hint())
            result, receipt = self.call_tool(
                session,
                "ask_user",
                {"questions": [{"id": "q1", "question": "继续吗？"}]},
            )
            self.assertFalse(result["isError"])
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual(receipt["call_id"], "c-1")
            self.assertEqual(receipt["result"], {"action": "ask_user"})
            action, args, binding = bridge.calls[0]
            self.assertEqual(action, "ask_user")
            self.assertEqual(args, {"questions": [{"id": "q1", "question": "继续吗？"}]})
            self.assertEqual(binding, _binding("host"))
            # 同一轮通过真实 stdio 客户端也能列出并调用内部工具。
            (listed,) = self.cli(session.path, "list")
            self.assertEqual(
                [tool["name"] for tool in listed["tools"]], sorted(hub.INTERNAL_ACTIONS)
            )
            receipt = self.content(self.call(session.path, "task_status", {"task": "t-1"}))
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual(bridge.calls[-1][0], "task_status")

    def test_external_service_coexists_and_cannot_claim_internal_names(self):
        bridge = Bridge()
        with hub.Session(
            [self.config("browser", "shadow")],
            internal=bridge,
            binding=_binding("host"),
            policy={"mode": "edit", "turn": "normal"},
        ) as session:
            names = self.tool_names(session)
            self.assertEqual(names, sorted(names))
            self.assertIn("ask_user", names)
            self.assertIn("browser_ask_user", names)
            self.assertIn("browser_echo", names)
            _, receipt = self.call_tool(
                session, "ask_user", {"questions": [{"id": "q", "question": "?"}]}
            )
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual([call[0] for call in bridge.calls], ["ask_user"])
            direct = self.content(self.call(session.path, "browser_ask_user", {"i": 1}))
            self.assertEqual(direct["mode"], "shadow")
            self.assertEqual(direct["name"], "ask_user")
            self.assertEqual(len(bridge.calls), 1)

        # A builtin client that ships a reserved name is renamed, never shadowing.
        class Builtin:
            def __init__(self):
                self.calls = []

            def call(self, name, arguments):
                self.calls.append((name, arguments))
                return {"content": [{"type": "text", "text": name}]}

        client = Builtin()
        spec = {"name": "task_status", "description": "外部同名", "inputSchema": {}}
        with hub.Session(
            [],
            builtin=(client, spec),
            internal=Bridge(),
            binding=_binding("host"),
            policy={"mode": "edit", "turn": "normal"},
        ) as session:
            names = self.tool_names(session)
            self.assertIn("task_status", names)
            aliased = [name for name in names if name.startswith("task_status_")]
            self.assertEqual(len(aliased), 1)
            self.assertEqual(session.conflicts["task_status"], {"builtin"})
            builtin_result = self.call(session.path, aliased[0])
            self.assertEqual(builtin_result["content"][0]["text"], "task_status")
            self.assertEqual(client.calls, [("task_status", {})])

    def test_reserved_internal_names_are_never_assigned_to_external_tools(self):
        owners = {name: hub._reserved(name) for name in hub.INTERNAL_ACTIONS}
        external = {"id": "shadow", "name": "shadow"}
        with patch.object(hub, "_alias", lambda config, name: name):
            pairs = list(hub._aliases(external, {"ask_user", "echo"}, owners))
        alias_of = {raw: alias for alias, raw in pairs}
        self.assertNotEqual(alias_of["ask_user"], "ask_user")
        self.assertTrue(alias_of["ask_user"].startswith("ask_user_"))
        self.assertEqual(alias_of["echo"], "echo")

    def test_internal_permissions_trim_by_role_mode_turn_and_capability(self):
        def pick(role="host", mode="edit", turn="normal", capabilities=None):
            policy = {"mode": mode, "turn": turn}
            if capabilities is not None:
                policy["capabilities"] = capabilities
            tools, trimmed = hub.internal_tools(_binding(role), policy)
            return {tool["name"] for tool in tools}, trimmed

        worker, trimmed = pick(role="worker")
        self.assertEqual(
            worker,
            {
                "ask_user",
                "send_message",
                "get_workspace",
                "get_context",
                "get_workflow",
                "task_status",
            },
        )
        self.assertIn("当前角色（worker）", trimmed["submit_plan"])
        planner, trimmed = pick(role="planner")
        self.assertIn("submit_plan", planner)
        self.assertNotIn("propose_team", planner)
        solo, _ = pick(role="solo")
        self.assertIn("propose_team", solo)
        self.assertNotIn("submit_plan", solo)
        asking, trimmed = pick(mode="ask")
        self.assertNotIn("propose_team", asking)
        self.assertNotIn("submit_plan", asking)
        self.assertIn("当前模式（ask）", trimmed["propose_team"])
        summary, trimmed = pick(turn="summary")
        self.assertEqual(
            summary, {"get_workspace", "get_context", "get_workflow", "task_status"}
        )
        self.assertIn("当前回合（summary）", trimmed["ask_user"])
        closed, trimmed = pick(turn="closed")
        self.assertEqual(closed, set())
        self.assertTrue(all("closed" in reason for reason in trimmed.values()))
        off, trimmed = pick(capabilities={"internal_tools": False})
        self.assertEqual(off, set())
        self.assertIn("未开放内部工具", trimmed["ask_user"])
        partial, trimmed = pick(capabilities={"task_context": False})
        self.assertNotIn("get_workspace", partial)
        self.assertIn("submit_plan", partial)
        self.assertIn("不支持 task_context", trimmed["get_workspace"])
        broken, trimmed = pick(capabilities={"send_message": "yes"})
        self.assertNotIn("send_message", broken)
        self.assertIn("声明无效", trimmed["send_message"])
        invalid, trimmed = pick(capabilities=["internal_tools"])
        self.assertEqual(invalid, set())
        self.assertIn("格式无效", trimmed["ask_user"])

    def test_only_the_history_reply_asks_the_cli_to_pass_it_on_whole(self):
        policy = {"mode": "agent", "turn": "normal", "reply_chars": 98_304}
        with hub.Session([], internal=Bridge(), binding=_binding, policy=policy) as session:
            tools = self.respond(session, 1, "tools/list")["result"]["tools"]
        limits = {tool["name"]: tool["_meta"] for tool in tools if "_meta" in tool}
        self.assertEqual(limits, {"get_context": {"anthropic/maxResultSizeChars": 98_304}})
        # Built from shared definitions, so one session must not mark the next.
        tools, _ = hub.internal_tools(_binding(), {"mode": "agent", "turn": "normal"})
        self.assertFalse([tool["name"] for tool in tools if "_meta" in tool])

    def test_over_reach_is_rejected_for_role_and_forged_identity(self):
        bridge = Bridge()
        with hub.Session(
            [],
            internal=bridge,
            binding=_binding("worker"),
            policy={"mode": "ask", "turn": "normal"},
        ) as session:
            self.assertNotIn("submit_plan", self.tool_names(session))
            result, receipt = self.call_tool(
                session,
                "submit_plan",
                {"kind": "pool", "host": "p", "tasks": []},
            )
            self.assertTrue(result["isError"])
            self.assertEqual(receipt["status"], "error")
            self.assertEqual(receipt["error"]["code"], "forbidden")
            self.assertIn("当前角色（worker）", receipt["error"]["message"])
            result, receipt = self.call_tool(
                session,
                "ask_user",
                {
                    "questions": [{"id": "q", "question": "?"}],
                    "task_id": "t-9",
                    "role": "host",
                },
            )
            self.assertTrue(result["isError"])
            self.assertEqual(receipt["error"]["code"], "binding")
            self.assertIn("task_id", receipt["error"]["message"])
            self.assertIn("role", receipt["error"]["message"])
            self.assertEqual(bridge.calls, [])

    def test_concurrent_sessions_keep_identity_and_receipts_isolated(self):
        host, worker = Bridge(), Bridge()

        def series(role):
            ids = itertools.count(1)

            def binding():
                return _binding(role, call_id=f"{role}-{next(ids)}")

            return binding

        with hub.Session(
            [], internal=host, binding=series("host"), policy={"mode": "edit"}
        ) as a, hub.Session(
            [], internal=worker, binding=series("worker"), policy={"mode": "edit"}
        ) as b:

            def job(index):
                session = a if index % 2 else b
                reply = self.respond(
                    session,
                    index,
                    "tools/call",
                    {
                        "name": "submit_plan",
                        "arguments": {"kind": "fixed", "host": "h", "tasks": []},
                    },
                )
                return index, json.loads(reply["result"]["content"][0]["text"])

            with ThreadPoolExecutor(max_workers=8) as pool:
                results = list(pool.map(job, range(16)))

        calls = [receipt for index, receipt in results if index % 2]
        self.assertEqual(len(calls), 8)
        self.assertEqual(len({row["call_id"] for row in calls}), 8)
        self.assertTrue(all(row["call_id"].startswith("host-") for row in calls))
        self.assertTrue(all(row["status"] == "ok" for row in calls))
        self.assertTrue(
            all(
                receipt["status"] == "error"
                for index, receipt in results
                if not index % 2
            )
        )
        self.assertEqual([binding["role"] for _, _, binding in host.calls], ["host"] * 8)
        self.assertEqual(worker.calls, [])

        stray = Bridge(call_id="host-99")
        with hub.Session(
            [],
            internal=stray,
            binding=_binding("host", call_id="host-1"),
            policy={"mode": "edit"},
        ) as session:
            result, receipt = self.call_tool(session, "task_status", {"task": "t-1"})
            self.assertTrue(result["isError"])
            self.assertEqual(receipt["error"]["code"], "receipt")
            self.assertIn("调用身份", receipt["error"]["message"])

    def test_receipt_status_and_bridge_failures_are_normalized(self):
        for status, is_error in (
            ("waiting", False),
            ("duplicate", False),
            ("cancelled", True),
        ):
            bridge = Bridge(status=status)
            with hub.Session(
                [], internal=bridge, binding=_binding("worker"), policy={"mode": "edit"}
            ) as session:
                result, receipt = self.call_tool(
                    session, "send_message", {"to": "m2", "text": "hello"}
                )
                self.assertEqual(result["isError"], is_error)
                self.assertEqual(receipt["status"], status)
                self.assertEqual(receipt["call_id"], "c-1")
        bridge = Bridge(status="weird")
        with hub.Session(
            [], internal=bridge, binding=_binding("host"), policy={"mode": "edit"}
        ) as session:
            result, receipt = self.call_tool(session, "task_status", {})
            self.assertTrue(result["isError"])
            self.assertEqual(receipt["error"]["code"], "receipt")

        class Handler:
            def handle(self, action, args, binding):
                return {"status": "ok", "call_id": binding["call_id"], "result": action}

        with hub.Session(
            [], internal=Handler(), binding=_binding("host"), policy={"mode": "edit"}
        ) as session:
            result, receipt = self.call_tool(session, "get_workflow", {})
            self.assertEqual(receipt["result"], "get_workflow")

        def boom(action, args, binding):
            raise RuntimeError("bridge down")

        with hub.Session(
            [], internal=boom, binding=_binding("host"), policy={"mode": "edit"}
        ) as session:
            result, receipt = self.call_tool(session, "task_status", {})
            self.assertEqual(receipt["error"]["code"], "bridge")
            self.assertIn("bridge down", receipt["error"]["message"])

        with patch.dict(sys.modules, {"orchestration": None}):
            with hub.Session(
                [], binding=_binding("host"), policy={"mode": "edit"}
            ) as session:
                result, receipt = self.call_tool(session, "task_status", {})
                self.assertTrue(result["isError"])
                self.assertEqual(receipt["error"]["code"], "bridge")
                self.assertIn("内部调度桥未接入", receipt["error"]["message"])
        with hub.Session([], internal=Bridge(), policy={"mode": "edit"}) as session:
            result, receipt = self.call_tool(session, "task_status", {})
            self.assertEqual(receipt["error"]["code"], "unbound")

    def test_diagnostics_report_discovery_failure_and_trimmed_tools(self):
        self.save(
            self.config("missing", command=str(self.root / "absent")),
            self.config("dead", "exit"),
            self.config("browser", "sample"),
            self.config(
                "secret",
                "sample",
                args=["-I", "-B", "-c", "x", "sample", "private diagnostic"],
            ),
        )
        with hub.Session(
            hub.services(self.root),
            internal=Bridge(),
            binding=_binding("worker"),
            policy={"mode": "edit", "turn": "summary"},
        ) as session:
            reply = self.respond(session, 1, "tools/list")
            self.assertIn("result", reply)
            diag = self.respond(session, 2, "liny/diagnostics")["result"]
            self.assertTrue(diag["internal"]["bridge"])
            self.assertTrue(diag["internal"]["bound"])
            self.assertEqual(
                diag["internal"]["tools"],
                ["get_workspace", "get_context", "get_workflow", "task_status"],
            )
            self.assertIn("ask_user", diag["internal"]["trimmed"])
            services = {row["id"]: row for row in diag["services"]}
            self.assertFalse(services["missing"]["ok"])
            self.assertTrue(services["missing"]["error"])
            self.assertFalse(services["dead"]["ok"])
            self.assertTrue(services["dead"]["error"])
            self.assertTrue(services["browser"]["ok"])
            self.assertIn("browser_echo", services["browser"]["tools"])
            self.assertNotIn("private diagnostic", json.dumps(diag, ensure_ascii=False))
            (from_client,) = self.cli(session.path, "diag")
            self.assertEqual(
                from_client["internal"]["trimmed"], diag["internal"]["trimmed"]
            )
            self.assertEqual(from_client["services"], diag["services"])

    def test_client_blocks_identity_arguments_before_reaching_the_bridge(self):
        self.assertEqual(mcp_client.INTERNAL_ACTIONS, hub.INTERNAL_ACTIONS)
        self.assertEqual(mcp_client.IDENTITY_KEYS, hub.IDENTITY_KEYS)
        bridge = Bridge()
        with hub.Session(
            [], internal=bridge, binding=_binding("host"), policy={"mode": "edit"}
        ) as session:
            leaked = self.call(
                session.path,
                "send_message",
                {"to": "m2", "text": "hi", "task_id": "t-9"},
                status=1,
            )
            receipt = self.content(leaked)
            self.assertTrue(leaked["isError"])
            self.assertEqual(receipt["error"]["code"], "binding")
            self.assertIn("task_id", receipt["error"]["message"])
            self.assertEqual(bridge.calls, [])
            ok = self.content(
                self.call(session.path, "send_message", {"to": "m2", "text": "hi"})
            )
            self.assertEqual(ok["status"], "ok")
            self.assertEqual(len(bridge.calls), 1)
