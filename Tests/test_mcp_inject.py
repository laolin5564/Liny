"""Offline tests: synthetic workspaces and a local, stateless stdio echo server."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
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

    def config(self, provider, argv):
        if provider == "codex":
            self.assertIn("app-server", argv)
            self.assertIn("--stdio", argv)
            self.assertNotIn("resume", argv)
            self.assertNotIn("--ignore-user-config", argv)
            self.assertNotIn("--sandbox", argv)
            text = next(arg for arg in argv if arg.startswith("mcp_servers.liny="))
            self.assertEqual(argv[argv.index(text) - 1], "-c")
            server = tomllib.loads(text)["mcp_servers"]["liny"]
            self.assertTrue(server["enabled"])
            self.assertNotIn("default_tools_approval_mode", server)
            return server
        if provider == "agy":
            path = self.workspace / ".agents/mcp_config.json"
            return json.loads(path.read_text())["mcpServers"]["liny"]
        path = self.workspace / ".grok/config.toml"
        return tomllib.loads(path.read_text())["mcp_servers"]["liny"]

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
                        text=True,
                        capture_output=True,
                        check=True,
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

    def test_existing_config_and_links_are_untouched(self):
        folder, _ = self.build("agy")
        outside = self.root / "outside"
        outside.mkdir()
        parent = self.workspace / ".agents"
        parent.symlink_to(outside)
        with mcp_inject.project("agy", self.workspace, folder) as active:
            self.assertFalse(active)
            self.assertFalse(list(outside.iterdir()))
        parent.unlink()
        parent.mkdir()
        existing = parent / "mcp_config.json"
        existing.write_bytes(b"custom")
        with mcp_inject.project("agy", self.workspace, folder) as active:
            self.assertFalse(active)
        self.assertEqual(existing.read_bytes(), b"custom")
        existing.unlink()
        existing.symlink_to(outside / "absent")
        with mcp_inject.project("agy", self.workspace, folder) as active:
            self.assertFalse(active)
        self.assertTrue(existing.is_symlink())
        self.assertFalse(list(outside.iterdir()))

    def test_failure_cleanup_keeps_other_files(self):
        folder, _ = self.build("grok")
        with self.assertRaises(InterruptedError):
            with mcp_inject.project("grok", self.workspace, folder):
                (self.workspace / ".grok/note").write_text("keep")
                raise InterruptedError()
        self.assertFalse((self.workspace / ".grok/config.toml").exists())
        self.assertEqual((self.workspace / ".grok/note").read_text(), "keep")

    def test_existing_directory_survives_cleanup(self):
        folder, _ = self.build("agy")
        parent = self.workspace / ".agents"
        parent.mkdir()
        before = parent.stat().st_ino
        with mcp_inject.project("agy", self.workspace, folder) as active:
            self.assertTrue(active)
        self.assertEqual(parent.stat().st_ino, before)
        self.assertFalse(list(parent.iterdir()))

    def test_ask_and_edit_argv_do_not_gain_broker_access(self):
        # For Codex the work mode is no longer passed in argv. Its broker
        # selection happens in provider_cli.run, tested with the fake server.
        for provider in ("agy", "grok"):
            for mode in ("ask", "edit"):
                with self.subTest(provider=provider, mode=mode):
                    folder = self.root / (provider + "-" + mode)
                    folder.mkdir()
                    argv, *_ = provider_cli._command(
                        provider, provider, "demo", "", mode, "", "test", [], folder
                    )
                    updated = mcp_inject.inject(
                        provider, argv, sys.executable, self.args, folder
                    )
                    self.assertEqual(updated, argv)
                    self.assertEqual(list(folder.iterdir()), [folder / "prompt"])

    def test_bad_argv_rejected(self):
        with self.assertRaises(ValueError):
            mcp_inject.inject(
                "grok", ["grok", "--permission-mode", "auto"], "relative", [], self.root
            )
        with self.assertRaises(ValueError):
            mcp_inject.inject(
                "agy", ["agy", "--mode", "auto"], "/bin/echo", ["\x00"], self.root
            )
        with self.assertRaises(ValueError):
            mcp_inject.inject("unknown", [], "/bin/echo", [], self.root)


if __name__ == "__main__":
    unittest.main()
