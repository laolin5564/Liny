"""Offline tests: synthetic workspaces and a local, stateless stdio echo server."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import tomllib
import unittest
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_hub
import mcp_inject
import provider_cli

ECHO = r"""
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    method = msg["method"]
    if method == "initialize":
        result = {"protocolVersion": msg["params"]["protocolVersion"],
                  "capabilities": {"tools": {}}, "serverInfo": {"name": "liny", "version": "1"}}
    elif method == "tools/list":
        result = {"tools": [{"name": "echo", "description": "Return the input text with a prefix.",
                  "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}},
                                  "required": ["text"]}, "annotations": {"readOnlyHint": True}}]}
    elif method == "tools/call":
        assert msg["params"]["name"] == "echo"
        out = "OK-" + msg["params"]["arguments"]["text"]
        result = {"content": [{"type": "text", "text": out}]}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)
"""


class InjectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="liny-mcp-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        self.stub = self.root / "回声 'with spaces' 🚀.py"
        self.stub.write_text(ECHO, encoding="utf-8")
        self.args = [
            "-I",
            "-B",
            str(self.stub),
            'line\n"slash\\tab\t\x7f',
            "--",
            "$HOME",
            "",
        ]

    def build(self, provider):
        folder = self.root / provider
        folder.mkdir()
        argv, *_ = provider_cli._command(
            provider,
            provider,
            "demo",
            "high",
            "agent",
            "318f3be0-b8d3-4b7c-837f-257b932e785b",
            "test",
            [],
            folder,
        )
        original = argv.copy()
        updated = mcp_inject.inject(provider, argv, sys.executable, self.args, folder)
        self.assertEqual(original, argv)
        return folder, updated

    def stage(self, provider, capability=None):
        """Build argv through provider_cli, then inject with a receipt."""
        folder = self.root / f"{provider}-stage"
        folder.mkdir()
        argv, *_ = provider_cli._command(
            provider,
            provider,
            "demo",
            "high",
            "agent",
            "318f3be0-b8d3-4b7c-837f-257b932e785b",
            "test",
            [],
            folder,
        )
        receipt: list = []
        updated = mcp_inject.inject(
            provider, argv, sys.executable, self.args, folder, capability, receipt=receipt
        )
        return folder, argv, updated, receipt

    def config(self, provider, argv):
        if provider == "codex":
            self.assertIn("app-server", argv)
            self.assertIn("--stdio", argv)
            self.assertNotIn("resume", argv)
            self.assertNotIn("--ignore-user-config", argv)
            self.assertNotIn("--sandbox", argv)
            text = next(arg for arg in argv if arg.startswith("mcp_servers.liny="))
            self.assertEqual(argv[argv.index(text) - 1], "-c")
            server = tomllib.loads(
                text.split("=", 1)[0] + " = " + text.split("=", 1)[1]
            )["mcp_servers"]["liny"]
            self.assertTrue(server["enabled"])
            self.assertNotIn("default_tools_approval_mode", server)
            return server
        if provider == "agy":
            path = self.workspace / ".agents/mcp_config.json"
            return json.loads(path.read_text())["mcpServers"]["liny"]
        path = self.workspace / ".grok/config.toml"
        return tomllib.loads(path.read_text())["mcp_servers"]["liny"]

    # ---- 原有注入行为：发现通道、运行、清理 ----

    def test_each_config_starts_stdio_echo_and_is_removed_before_merge(self):
        messages = [
            (
                "initialize",
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "test", "version": "1"},
                },
            ),
            ("notifications/initialized", {}),
            ("tools/list", {}),
            ("tools/call", {"name": "echo", "arguments": {"text": "test"}}),
        ]
        payload = ""
        for i, (method, params) in enumerate(messages):
            msg = {"jsonrpc": "2.0", "method": method, "params": params}
            if not method.startswith("notifications/"):
                msg["id"] = i
            payload += json.dumps(msg) + "\n"
        for provider in ("codex", "agy", "grok"):
            with self.subTest(provider=provider):
                folder, argv = self.build(provider)
                with mcp_inject.project(provider, self.workspace, folder) as active:
                    self.assertTrue(active)
                    server = self.config(provider, argv)
                    self.assertEqual(server["command"], sys.executable)
                    self.assertEqual(server["args"], self.args)
                    run = subprocess.run(
                        [server["command"], *server["args"]],
                        input=payload,
                        capture_output=True,
                        text=True,
                        cwd=self.workspace,
                        env={"HOME": str(self.root)},
                        timeout=6,
                    )
                    rows = [
                        json.loads(line)["result"] for line in run.stdout.splitlines()
                    ]
                    self.assertEqual(rows[1]["tools"][0]["name"], "echo")
                    self.assertEqual(rows[2]["content"][0]["text"], "OK-test")
                self.assertEqual(list(self.workspace.iterdir()), [])

    def test_existing_directory_survives_cleanup(self):
        parent = self.workspace / ".agents"
        parent.mkdir()
        before = parent.stat().st_ino
        folder, argv = self.build("agy")
        with mcp_inject.project("agy", self.workspace, folder) as active:
            self.assertTrue(active)
        self.assertEqual(parent.stat().st_ino, before)
        self.assertFalse(list(parent.iterdir()))

    # ---- 配置保留 ----

    def test_existing_config_and_links_are_untouched(self):
        folder, _ = self.build("agy")
        outside = self.root / "outside"
        outside.mkdir()
        parent = self.workspace / ".agents"
        parent.mkdir()
        existing = parent / "mcp_config.json"
        existing.write_bytes(b"custom")
        receipt: list = []
        with mcp_inject.project(
            "agy", self.workspace, folder, receipt=receipt
        ) as active:
            self.assertFalse(active)
        self.assertEqual(existing.read_bytes(), b"custom")
        self.assertEqual([item.reason for item in receipt], ["config-preserved"])
        self.assertEqual(receipt[0].channel, mcp_inject.BRIDGE)
        existing.unlink()
        existing.symlink_to(outside / "absent")
        receipt = []
        with mcp_inject.project("agy", self.workspace, folder, receipt=receipt) as active:
            self.assertFalse(active)
        self.assertEqual([item.reason for item in receipt], ["config-preserved"])
        self.assertFalse(list(outside.iterdir()))
        existing.unlink()
        parent.rmdir()
        parent.symlink_to(outside)
        receipt = []
        with mcp_inject.project("agy", self.workspace, folder, receipt=receipt) as active:
            self.assertFalse(active)
        self.assertEqual([item.reason for item in receipt], ["config-occupied"])
        parent.unlink()
        outside.rmdir()
        empty = self.root / "empty-run"
        empty.mkdir()
        receipt = []
        with mcp_inject.project("agy", self.workspace, empty, receipt=receipt) as active:
            self.assertFalse(active)
        self.assertEqual([item.reason for item in receipt], ["staging-missing"])
        self.assertFalse((self.workspace / ".agents").exists())

    # ---- 模式与既有 argv 约束 ----

    def test_ask_and_edit_argv_do_not_gain_broker_access(self):
        # For Codex the work mode is no longer passed in argv. Its broker
        # selection happens in provider_cli.run, tested with a fake broker.
        for mode in ("ask", "edit"):
            with self.subTest(mode=mode):
                folder = self.root / f"codex-{mode}"
                folder.mkdir()
                argv, *_ = provider_cli._command(
                    "codex",
                    "codex",
                    "demo",
                    "high",
                    mode,
                    "318f3be0-b8d3-4b7c-837f-257b932e785b",
                    "test",
                    [],
                    folder,
                )
                updated = mcp_inject.inject("codex", argv, sys.executable, self.args, folder)
                self.assertNotIn("--sandbox", updated)
                self.assertNotIn("--ask-for-approval", updated)
                for provider in ("agy", "grok"):
                    if mode == "agent":
                        continue
                    folder = self.root / f"{provider}-{mode}"
                    folder.mkdir()
                    argv, *_ = provider_cli._command(
                        provider,
                        provider,
                        "demo",
                        "high",
                        mode,
                        "318f3be0-b8d3-4b7c-837f-257b932e785b",
                        "test",
                        [],
                        folder,
                    )
                    receipt: list = []
                    updated = mcp_inject.inject(
                        provider, argv, sys.executable, self.args, folder, receipt=receipt
                    )
                    self.assertEqual(updated, argv)
                    self.assertEqual([item.reason for item in receipt], ["mode-without-tools"])
                    self.assertEqual(receipt[0].channel, mcp_inject.BRIDGE)
                    self.assertEqual(list(folder.iterdir()), [folder / "prompt"])

    # ---- 无外部服务、内外并存、开关独立 ----

    def tools_file(self, servers=None, enabled=True):
        path = self.root / "Tools.json"
        path.write_text(
            json.dumps({"enabled": enabled, "servers": servers or []}), encoding="utf-8"
        )
        return path

    def test_without_external_services_internal_tools_are_still_injected(self):
        self.assertEqual(mcp_hub.services(self.root, "codex"), [])
        for provider in ("codex", "agy", "grok"):
            with self.subTest(provider=provider):
                item = mcp_inject.plan(provider, {"internal_tools": True}, root=self.root)
                self.assertEqual(item.status, "injected")
                self.assertEqual(item.channel, "cli-mcp")
                self.assertEqual(item.external, ())
                self.assertEqual(item.public()["external"], [])
        self.tools_file(enabled=False)
        for provider in ("codex", "agy", "grok"):
            with self.subTest(provider=provider, services="off"):
                item = mcp_inject.plan(provider, root=self.root)
                self.assertEqual(item.status, "injected")
                self.assertEqual(item.external, ())

    def test_external_services_coexist_without_entering_cli_config(self):
        self.tools_file(
            [
                {
                    "id": "github",
                    "name": "GitHub",
                    "command": "/usr/bin/true",
                    "args": ["--external-only"],
                    "providers": ["codex", "agy", "grok"],
                    "enabled": True,
                }
            ]
        )
        self.assertEqual(mcp_hub.services(self.root, "codex")[0]["name"], "GitHub")
        for provider in ("codex", "agy", "grok"):
            with self.subTest(provider=provider):
                folder, argv = self.root / f"coexist-{provider}", None
                folder.mkdir()
                argv, *_ = provider_cli._command(
                    provider,
                    provider,
                    "demo",
                    "high",
                    "agent",
                    "318f3be0-b8d3-4b7c-837f-257b932e785b",
                    "test",
                    [],
                    folder,
                )
                receipt: list = []
                updated = mcp_inject.inject(
                    provider,
                    argv,
                    sys.executable,
                    self.args,
                    folder,
                    {"internal_tools": True},
                    receipt=receipt,
                    root=self.root,
                )
                self.assertEqual(receipt[0].status, "injected")
                self.assertEqual(receipt[0].external, ("GitHub",))
                self.assertNotIn("--external-only", " ".join(updated))
                if provider == "codex":
                    self.assertNotIn("external-only", " ".join(updated))
                    continue
                with mcp_inject.project(provider, self.workspace, folder) as active:
                    self.assertTrue(active)
                    path = (
                        self.workspace / ".agents/mcp_config.json"
                        if provider == "agy"
                        else self.workspace / ".grok/config.toml"
                    )
                    text = path.read_text()
                    self.assertIn("liny", text)
                    self.assertNotIn("github", text)
                    self.assertNotIn("--external-only", text)

    def test_desktop_and_browser_switches_never_gate_internal_tools(self):
        for provider in ("codex", "agy", "grok"):
            with self.subTest(provider=provider):
                item = mcp_inject.plan(
                    provider, {"desktop": False, "browser": False}, root=self.root
                )
                self.assertEqual(item.status, "injected")
                self.assertEqual(item.reason, "injected")
                off = mcp_inject.plan(
                    provider,
                    {"desktop": True, "browser": True, "internal_tools": False},
                    root=self.root,
                )
                self.assertEqual(off.status, "skipped")
                self.assertEqual(off.reason, "internal-tools-off")
                self.assertEqual(off.channel, "none")

    # ---- 无 MCP、发现方式与降级原因 ----

    def test_no_cli_mcp_degrades_with_concrete_reason(self):
        for provider in ("codex", "agy", "grok"):
            with self.subTest(provider=provider):
                item = mcp_inject.plan(provider, {"mcp": False}, root=self.root)
                self.assertEqual(item.status, "degraded")
                self.assertEqual(item.reason, "cli-mcp-off")
                self.assertEqual(item.channel, mcp_inject.BRIDGE)
                self.assertIn("控制桥", item.detail)
                folder, argv, updated, receipt = self.stage(provider, {"mcp": False})
                self.assertEqual(updated, argv)
                self.assertEqual([entry.reason for entry in receipt], ["cli-mcp-off"])
                self.assertFalse(
                    [
                        path
                        for path in folder.rglob("*")
                        if path.name in ("mcp_config.json", "config.toml")
                    ]
                )
        folder, _ = self.build("agy")
        receipt: list = []
        with mcp_inject.project(
            "agy", self.workspace, folder, {"mcp": False}, receipt=receipt
        ) as active:
            self.assertFalse(active)
        self.assertEqual([entry.reason for entry in receipt], ["cli-mcp-off"])
        self.assertFalse((self.workspace / ".agents").exists())
        for provider in ("codex", "agy", "grok"):
            self.assertEqual(mcp_inject.permissions(provider, {"mcp": False}), [])

    def test_discovery_follows_capabilities(self):
        for provider in ("codex", "agy", "grok"):
            method = mcp_inject.CODEX if provider == "codex" else mcp_inject.AGY
            chosen = mcp_inject.plan(provider, {"discovery": method.discovery})
            self.assertEqual(chosen.status, "injected")
            wrong = "project" if method.discovery == "argv" else "argv"
            denied = mcp_inject.plan(provider, {"discovery": wrong})
            self.assertEqual(denied.status, "degraded")
            self.assertEqual(denied.reason, "discovery-unsupported")
            self.assertEqual(denied.channel, mcp_inject.BRIDGE)
            self.assertIn(wrong, denied.detail)
        nested = mcp_inject.plan("codex", {"mcp": {"enabled": True, "discovery": "project"}})
        self.assertEqual(nested.reason, "discovery-unsupported")
        names = mcp_inject.limits(SimpleNamespace(internal_tools=True, mcp=False))
        self.assertFalse(names.cli_mcp)
        self.assertTrue(names.internal_tools)

    def test_providers_without_cli_mcp_report_support_gap(self):
        for provider in ("claude", "deepseek", "custom"):
            with self.subTest(provider=provider):
                item = mcp_inject.plan(provider, {"internal_tools": True})
                self.assertEqual(item.status, "degraded")
                self.assertEqual(item.reason, "provider-unsupported")
                self.assertEqual(item.channel, mcp_inject.BRIDGE)
        unknown = mcp_inject.plan("unknown")
        self.assertEqual(unknown.reason, "provider-unsupported")

    # ---- 权限裁剪 ----

    def test_permissions_trim_with_allowed_tools(self):
        self.assertEqual(mcp_inject.permissions("codex"), [])
        self.assertEqual(
            mcp_inject.permissions("agy"),
            ["--settings", '{"permissions":{"allow":["mcp(liny/*)"]}}'],
        )
        self.assertEqual(mcp_inject.permissions("grok"), ["--allow", "MCPTool(liny__*)"])
        agy = mcp_inject.permissions("agy", {"allowed_tools": ["ask_user", "task_status"]})
        self.assertEqual(agy[0], "--settings")
        self.assertEqual(
            json.loads(agy[1]),
            {"permissions": {"allow": ["mcp(liny/ask_user)", "mcp(liny/task_status)"]}},
        )
        self.assertEqual(
            mcp_inject.permissions("grok", {"allowed_tools": "ask_user, task_status"}),
            ["--allow", "MCPTool(liny__ask_user)", "--allow", "MCPTool(liny__task_status)"],
        )
        self.assertEqual(mcp_inject.permissions("agy", {"allowed_tools": []}), [])
        self.assertEqual(mcp_inject.permissions("agy", {"permissions": False}), [])
        self.assertEqual(mcp_inject.permissions("agy", {"mcp": False}), [])
        self.assertEqual(
            mcp_inject.permissions(
                "agy", {"permissions": {"allowed_tools": ["send_message"]}}
            ),
            ["--settings", '{"permissions":{"allow":["mcp(liny/send_message)"]}}'],
        )
        self.assertEqual(
            mcp_inject.permissions("agy", {"tools": ["ask_user"]}),
            ["--settings", '{"permissions":{"allow":["mcp(liny/ask_user)"]}}'],
        )

    # ---- 私有传输信息不进入用户正文 ----

    def test_private_transport_stays_out_of_user_text(self):
        request = {
            "version": 1,
            "user": {"text": "推送上线吧\n顺手看一眼截图", "attachments": []},
            "runtime": {"provider": "agy", "mode": "agent"},
            "context": [{"source": "workspace", "kind": "file", "data": {"path": "a.md"}}],
            "capabilities": {
                "internal_tools": True,
                "socket": "/private/tmp/liny-turn/m.sock",
            },
        }
        before = deepcopy(request)
        folder = self.root / "private"
        folder.mkdir()
        argv, *_ = provider_cli._command(
            "agy",
            "agy",
            "demo",
            "high",
            "agent",
            "318f3be0-b8d3-4b7c-837f-257b932e785b",
            request["user"]["text"],
            [],
            folder,
        )
        receipt: list = []
        mcp_inject.inject(
            "agy",
            argv,
            sys.executable,
            self.args,
            folder,
            request["capabilities"],
            receipt=receipt,
        )
        self.assertEqual(request, before)
        item = receipt[0]
        self.assertIn(sys.executable, item.private)
        self.assertIn("/private/tmp/liny-turn/m.sock", item.private)
        self.assertIn(self.args[2], item.private)
        self.assertEqual(mcp_inject.prompt_text(item), "")
        self.assertFalse(mcp_inject.contains_private(request["user"]["text"], item))
        self.assertNotIn(sys.executable, item.detail)
        self.assertNotIn("m.sock", item.detail)
        self.assertNotIn("m.sock", json.dumps(item.public(), ensure_ascii=False))
        leak = f"先运行 {sys.executable} {' '.join(self.args)} 再看 /private/tmp/liny-turn/m.sock"
        self.assertTrue(mcp_inject.contains_private(leak, item))
        self.assertTrue(mcp_inject.contains_private(leak, item.private))
        self.assertTrue(
            mcp_inject.contains_private(
                "socket=/private/tmp/liny-turn/m.sock", "/private/tmp/liny-turn/m.sock"
            )
        )
        self.assertFalse(mcp_inject.contains_private("推送上线吧", item))

    # ---- 注入失败 ----

    def test_bad_argv_rejected(self):
        with self.assertRaises(ValueError):
            mcp_inject.inject(
                "grok", ["grok", "--permission-mode", "auto"], "relative", [], self.root
            )
        with self.assertRaises(ValueError):
            mcp_inject.inject(
                "agy", ["agy", "--mode", "auto"], sys.executable, ["bad\x00arg"], self.root
            )
        with self.assertRaises(ValueError):
            mcp_inject.inject("agy", ["agy", "--mode", "auto"], sys.executable, 3, self.root)
        with self.assertRaises(ValueError):
            mcp_inject.inject("unknown", [], "/bin/echo", [], self.root)

    def test_injection_failure_reports_reason(self):
        with self.assertRaises(mcp_inject.InjectionError) as relative:
            mcp_inject.inject(
                "grok", ["grok", "--permission-mode", "auto"], "relative", [], self.root
            )
        self.assertEqual(relative.exception.reason, "invalid-command")
        folder = self.root / "locked"
        folder.mkdir()
        argv, *_ = provider_cli._command(
            "agy",
            "agy",
            "demo",
            "high",
            "agent",
            "318f3be0-b8d3-4b7c-837f-257b932e785b",
            "test",
            [],
            folder,
        )
        folder.chmod(0o500)
        self.addCleanup(folder.chmod, 0o700)
        receipt: list = []
        with self.assertRaises(mcp_inject.InjectionError) as locked:
            mcp_inject.inject(
                "agy",
                argv,
                sys.executable,
                self.args,
                folder,
                receipt=receipt,
            )
        self.assertEqual(locked.exception.reason, "staging-failed")
        self.assertEqual(receipt, [])

    def test_staging_occupies_only_once(self):
        folder, argv = self.build("agy")
        receipt: list = []
        again = mcp_inject.inject(
            "agy", argv, sys.executable, self.args, folder, receipt=receipt
        )
        self.assertEqual(again, argv)
        self.assertEqual([item.reason for item in receipt], ["staging-exists"])
        with mcp_inject.project("agy", self.workspace, folder) as active:
            self.assertTrue(active)


if __name__ == "__main__":
    unittest.main()
