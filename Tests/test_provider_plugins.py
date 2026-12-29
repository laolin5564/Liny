"""Source-defined offline adapters exercise the same public entry points as built-ins."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import deepseek
import engine
import mcp_inject
import provider_cli as cli
import provider_plugins as plugins
import provider_registry as providers
import quota
from provider_stream import PublicError


# No network, accounts or existing command-line installations. This fixture
# deliberately speaks a JSON line protocol unknown to every built-in adapter.
ECHO = r'''
import json, sys
from pathlib import Path

args = sys.argv[1:]
if args == ["--version"]:
    print("offline-test 2.0.0")
elif args == ["--models"]:
    print("echo-model")
else:
    assert args[:2] == ["--model", "echo-model"]
    assert len(args) >= 4 and args[2] == "--mode"
    assert "离线消息" in sys.stdin.read()
    config = Path(".fixture/mcp.json")
    if args[3] == "agent":
        assert args[4:] == ["--tool", "liny"]
        assert json.loads(config.read_text()) == {"command": "/fixture", "args": ["--stdio"]}
    else:
        assert len(args) == 4 and not config.exists()
    print("private-banner")
    print(json.dumps({"session": "15acc724-405c-489c-af21-f5851f532d99"}))
    print(json.dumps({"visible": "已收到", "debug": "private-log"}))
    print(json.dumps({"tokens": 7}))
'''


def fixture_account(exe, cancelled):
    status, text = cli._check(exe, ["--models"], cancelled)
    if status != 0:
        raise PublicError("测试客户端不可用。")
    return [dict(id=text.strip(), title="回声模型", alias="", efforts=["low"])]


def fixture_command(exe, model, _effort, mode, native, prompt, _images, folder):
    source = folder / "prompt"
    source.write_text(prompt, encoding="utf-8")
    return [exe, "--model", model, "--mode", mode], source, native


def fixture_event(stream, event):
    if "session" in event:
        stream._init(event["session"])
    if "visible" in event:
        stream._answer("response", event["visible"])
    if "tokens" in event:
        stream._complete({"usage": {"output_tokens": event["tokens"]}})


def fixture_protocol():
    return providers.CLIAdapter(
        account=fixture_account,
        command=fixture_command,
        default_first=True,
        injection=mcp_inject.MCPProfile(
            configure=lambda _argv, command, args: json.dumps(dict(command=command, args=args)),
            project=(".fixture", "mcp.json"),
            required_pair=("--mode", "agent"),
            permissions=("--tool", "liny"),
        ),
    )


ECHO_PLUGIN = providers.Provider(
    id="offline_echo",
    title="离线回声",
    short="回声",
    transport="cli",
    aliases=("回声", "Echo"),
    probe=plugins.cli_probe,
    run=plugins.cli_run,
    cli=fixture_protocol,
    parse=fixture_event,
    read_quota=lambda: {"status": "ok", "windows": [{"label": "示例", "remaining": 72}]},
    quota_source="离线样本",
    tools=True,
    mcp=True,
    usage=True,
    modes=("ask", "agent"),
    efforts=("low",),
    model_context=(("echo-model", 8192),),
)


class ProviderPluginTests(unittest.TestCase):
    def setUp(self):
        # Each test adds a provider after import. Do not leak it to another test.
        self.enterContext(patch.dict(providers._PROVIDERS))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.workspace = root / "copy"
        self.workspace.mkdir()
        self.stage = root / "Runs" / "job"
        self.stage.mkdir(parents=True)
        self.events = []
        self.message = {"message": {"content": [{"type": "text", "text": "离线消息"}]}}

    def invoke(self, provider="offline_echo", **options):
        config = dict(provider=provider, model="echo-model", mode="ask") | options
        providers.run_local(
            self.workspace, self.stage, self.message, config,
            self.events.append, lambda: False, key="synthetic-key",
        )

    def test_builtin_declarations_are_public_snapshots(self):
        self.assertEqual(providers.ids(), ("claude", "codex", "agy", "grok", "deepseek"))
        self.assertEqual(providers.local_ids(), ("codex", "agy", "grok", "deepseek"))
        self.assertEqual(providers.names()["agy"], "Gemini")
        self.assertIn("克劳德", providers.aliases()["claude"])
        self.assertEqual(providers.quota_sources(), quota.SOURCES)
        rows = {row["id"]: row for row in json.loads(json.dumps(providers.catalog()))}
        self.assertEqual(rows["claude"]["transport"], "mini")
        self.assertEqual(rows["deepseek"]["transport"], "api")
        self.assertFalse(rows["grok"]["images"])
        self.assertEqual([k for k, v in rows.items() if v["defaultOff"]], ["grok", "deepseek"])
        for key, row in rows.items():
            for field in ("tools", "mcp", "resume", "steering", "quota", "usage"):
                self.assertIs(row[field], True)
            self.assertNotIn("run", row)
            self.assertNotIn("key", row)
            self.assertTrue(providers.supports_mcp(key, "agent"))
            self.assertFalse(providers.supports_mcp(key, "edit"))
            self.assertFalse(providers.supports_mcp(key, "ask"))
            self.assertEqual(row["contextChars"], providers.context_chars(key, ""))
        providers.catalog()[0]["modes"].clear()
        self.assertEqual(providers.get("claude").modes, ("ask", "edit", "agent"))
        self.assertEqual(providers.context_chars("claude", "opus[1m]"), 131_072)
        self.assertEqual(providers.context_chars("unknown", "opus[1m]"), 65_536)
        self.assertEqual(providers.context_chars("claude", "other"), 65_536)
        self.assertFalse(providers.supports_mcp("unknown", "agent"))

    def test_engine_publishes_catalog_even_for_disabled_providers(self):
        transport = Mock()
        service = engine.Engine(self.stage.parent.parent, transport, self.events.append)
        service.configure_agents({"enabled": [], "deepseekKey": "synthetic-key"})
        with patch.object(providers, "probe") as probe:
            service.restore()
        probe.assert_not_called()
        transport.doctor.assert_not_called()
        ready = [event for event in self.events if event.get("kind") == "ready"]
        self.assertEqual(len(ready), 1)
        self.assertEqual(ready[0]["capabilities"], providers.catalog())
        self.assertNotIn("synthetic-key", json.dumps(ready))
        self.assertEqual(
            set(ready[0]["capabilities"][0]),
            {
                "id", "title", "short", "transport", "images", "modes", "efforts",
                "tools", "mcp", "resume", "steering", "usage", "capabilities", "quota",
                "defaultOff", "contextChars",
            },
        )

    def test_custom_cli_probe_run_stream_quota_and_mcp(self):
        providers.register(ECHO_PLUGIN)
        key = ECHO_PLUGIN.id
        self.assertEqual(providers.names()[key], "回声")
        self.assertIn(key, providers.local_ids())
        self.assertEqual(providers.catalog()[-1]["modes"], ["ask", "agent"])
        self.assertEqual(providers.context_chars(key, "echo-model"), 8192)
        self.assertEqual(providers.context_chars(key, "unknown"), 65_536)
        self.assertEqual(providers.quota_sources()[key], "离线样本")
        snapshot = quota.read(key, Mock(), "synthetic-key")
        self.assertEqual(snapshot["windows"][0]["remaining"], 72)
        self.assertEqual(snapshot["source"], "离线样本")

        home = self.workspace.parent / "home"
        exe = home / ".local" / "bin" / key
        exe.parent.mkdir(parents=True)
        exe.write_text("#!" + sys.executable + "\n" + ECHO, encoding="utf-8")
        exe.chmod(0o700)
        self.enterContext(patch.object(Path, "home", return_value=home))
        report = providers.probe(key, transport=Mock(), key="synthetic-key")
        self.assertTrue(report["available"], report)
        self.assertEqual(report["version"], "2.0.0")
        self.assertEqual(report["defaultModel"], "echo-model")
        self.assertEqual(report["title"], "离线回声")
        self.assertEqual(report["models"][0]["efforts"], ["low"])

        services = self.enterContext(patch.object(cli.mcp_hub, "services", return_value=[{}]))
        session = self.enterContext(patch.object(cli.mcp_hub, "Session"))
        hub = session.return_value.__enter__.return_value
        hub.hint.return_value = "离线工具"
        hub.client.return_value = ("/fixture", ["--stdio"])
        for mode in ("ask", "agent"):
            self.events.clear()
            self.invoke(mode=mode, effort="low")
            self.assertEqual([e["type"] for e in self.events], ["system", "assistant", "result"])
            self.assertEqual(self.events[1]["message"]["content"][0]["text"], "已收到")
            self.assertEqual(self.events[-1]["usage"]["output_tokens"], 7)
            self.assertNotIn("private-", repr(self.events))
            self.assertNotIn("synthetic-key", repr(self.events))
            self.assertFalse(list(self.workspace.iterdir()))
            self.assertFalse(list((self.stage / ".local" / "tmp").iterdir()))
            if mode == "ask":
                services.assert_not_called()
                session.assert_not_called()
        services.assert_called_once_with(self.stage.parent.parent, key)
        hub.client.assert_called_once_with()

    def test_registration_controls_unsupported_inputs_before_execution(self):
        run = Mock()
        probe = Mock(return_value={"id": "simple"})
        simple = providers.Provider(
            id="simple", title="文本示例", short="文本", transport="api",
            probe=probe, run=run, modes=("ask",),
        )
        providers.register(simple)
        for options in ({"mode": "agent"}, {"effort": "high"}, {"resume": True}):
            with self.subTest(options=options), self.assertRaises(PublicError):
                self.invoke("simple", **options)
        self.message["message"]["content"].append({"type": "image"})
        with self.assertRaisesRegex(PublicError, "图片"):
            self.invoke("simple")
        self.message["message"]["content"].pop()
        run.assert_not_called()
        self.assertFalse(providers.supports_mcp("simple", "agent"))
        self.assertNotIn("simple", providers.quota_sources())
        snapshot = quota.read("simple", Mock())
        self.assertEqual(snapshot["status"], "unavailable")
        self.assertIn("没有可查询", snapshot["message"])
        with self.assertRaises(ValueError):
            mcp_inject.inject("simple", ["simple"], "/fixture", [], self.stage)
        providers.probe("simple", transport=Mock(), key="synthetic-key")
        probe.assert_called_once_with("simple")
        self.invoke("simple")
        run.assert_called_once()
        self.assertEqual(run.call_args.kwargs, {})
        self.assertNotIn("synthetic-key", repr(run.call_args))

    def test_registration_and_credential_boundaries(self):
        for bad in (
            replace(ECHO_PLUGIN, id="../bad"),
            replace(ECHO_PLUGIN, id="claude"),
            replace(ECHO_PLUGIN, modes=("invalid",)),
            replace(ECHO_PLUGIN, tools=False),
            replace(ECHO_PLUGIN, context=-1),
            replace(ECHO_PLUGIN, quota_source=""),
            replace(ECHO_PLUGIN, run=None),
        ):
            with self.subTest(id=bad.id), self.assertRaises(ValueError):
                providers.register(bad)
        with self.assertRaises(ValueError):
            providers.get("unregistered")
        with self.assertRaisesRegex(PublicError, "Claude Code"):
            self.invoke("claude")
        transport = Mock()
        transport.doctor.return_value = {"online": True}
        self.assertEqual(providers.probe("claude", transport=transport), {"online": True})
        transport.doctor.assert_called_once_with()

        with patch.object(cli, "probe") as check, patch.object(cli, "run") as run:
            providers.probe("codex", transport=transport, key="synthetic-key")
            self.invoke("codex")
            check.assert_called_once_with("codex")
            run.assert_called_once()
            self.assertNotIn("synthetic-key", repr(run.call_args))
        with patch.object(deepseek, "probe") as check, patch.object(deepseek, "run") as run:
            providers.probe("deepseek", transport=transport, key="synthetic-key")
            self.invoke("deepseek")
            check.assert_called_once_with("synthetic-key")
            self.assertEqual(run.call_args.args[-1], "synthetic-key")
        with patch.object(deepseek, "balance", return_value={"windows": []}) as balance:
            quota.read("deepseek", transport, "synthetic-key")
            balance.assert_called_once_with("synthetic-key")
        self.assertNotIn("synthetic-key", json.dumps(providers.catalog()))

    def capability_plugin(self, pid="caps_plugin", **options):
        defaults = dict(
            id=pid,
            title="能力样本",
            short="能力",
            transport="cli",
            probe=plugins.cli_probe,
            run=plugins.cli_run,
            modes=("ask", "agent"),
            efforts=("low",),
        )
        defaults.update(options)
        return providers.Provider(**defaults)

    def test_capability_declarations_cover_each_axis_for_builtins(self):
        rows = {row["id"]: row for row in json.loads(json.dumps(providers.catalog()))}
        expected = {
            "claude": ("system", "queue", "mcp", "structured", "images"),
            "codex": ("developer", "native", "mcp", "structured", "images"),
            "agy": ("system", "queue", "mcp", "structured", "images"),
            "grok": ("system", "queue", "mcp", "structured", "none"),
            "deepseek": ("system", "queue", "native", "structured", "images"),
        }
        for pid, axes in expected.items():
            cap = rows[pid]["capabilities"]
            self.assertEqual(cap["version"], providers.CAPABILITIES_VERSION)
            self.assertIs(cap["declared"], True)
            self.assertEqual(
                (
                    cap["instructions"],
                    cap["ask"],
                    cap["internal_tools"],
                    cap["task_channel"],
                    cap["attachments"],
                ),
                axes,
            )
            self.assertIs(cap["resume"], True)
            self.assertIs(cap["steering"], True)
            self.assertEqual(cap["degraded"], {})
            self.assertEqual(providers.capabilities(pid), cap)
            for field in providers.CAPABILITY_FIELDS:
                self.assertIn(field, cap)
        self.assertTrue(providers.supports_capability("codex", "ask", value="native"))
        self.assertEqual(providers.capability_reason("codex", "ask", value="native"), "")
        self.assertFalse(providers.supports_capability("claude", "ask", value="native"))
        self.assertIn("queue", providers.capability_reason("claude", "ask", value="native"))
        self.assertFalse(providers.supports_capability("grok", "attachments"))
        self.assertFalse(providers.supports_capability("codex", "telepathy"))
        self.assertIn("未知能力", providers.capability_reason("codex", "telepathy"))
        self.assertIn("未知智能体", providers.capability_reason("missing", "ask"))

    def test_legacy_plugin_without_capabilities_degrades_with_reasons(self):
        providers.register(ECHO_PLUGIN)
        cap = providers.capabilities(ECHO_PLUGIN.id)
        self.assertEqual(cap["version"], providers.CAPABILITIES_VERSION)
        self.assertIs(cap["declared"], False)
        self.assertEqual(cap["instructions"], "none")
        self.assertEqual(cap["ask"], "queue")
        self.assertEqual(cap["internal_tools"], "mcp")
        self.assertEqual(cap["task_channel"], "text")
        self.assertEqual(cap["attachments"], "none")
        self.assertIs(cap["resume"], False)
        self.assertIs(cap["steering"], False)
        self.assertIn("legacy", cap["degraded"])
        self.assertIn("原生提问", cap["degraded"]["ask"])
        self.assertIn("结构化任务通道", cap["degraded"]["task_channel"])
        self.assertEqual(
            providers.capability_reason(ECHO_PLUGIN.id, "instructions"),
            cap["degraded"]["instructions"],
        )
        self.assertTrue(providers.supports_capability(ECHO_PLUGIN.id, "ask", value="queue"))
        self.assertFalse(providers.supports_capability(ECHO_PLUGIN.id, "ask", value="native"))
        self.assertIn(
            "原生提问", providers.capability_reason(ECHO_PLUGIN.id, "ask", value="native")
        )
        self.assertTrue(providers.supports_mcp(ECHO_PLUGIN.id, "agent"))

    def test_partial_capabilities_fill_missing_fields_with_reasons(self):
        partial = self.capability_plugin(
            pid="partial_caps",
            tools=True,
            mcp=True,
            capabilities={"ask": "native"},
        )
        providers.register(partial)
        cap = providers.capabilities("partial_caps")
        self.assertIs(cap["declared"], True)
        self.assertEqual(cap["version"], 1)
        self.assertEqual(cap["ask"], "native")
        self.assertEqual(cap["internal_tools"], "mcp")
        self.assertEqual(cap["task_channel"], "text")
        self.assertIn("缺少 version", cap["degraded"]["version"])
        self.assertIn("缺少能力字段 instructions", cap["degraded"]["instructions"])
        self.assertIn("缺少能力字段 steering", cap["degraded"]["steering"])
        self.assertNotIn("ask", cap["degraded"])
        self.assertTrue(providers.supports_capability("partial_caps", "ask", value="native"))
        self.assertEqual(providers.capability_reason("partial_caps", "ask", value="native"), "")

    def test_unknown_versions_and_capability_names_report_explicit_reasons(self):
        future = self.capability_plugin(
            pid="future_caps",
            tools=True,
            mcp=True,
            capabilities={"version": 2, "instructions": "developer", "ask": "native"},
        )
        providers.register(future)
        cap = providers.capabilities("future_caps")
        self.assertIs(cap["declared"], False)
        self.assertEqual(cap["instructions"], "none")
        self.assertEqual(cap["ask"], "queue")
        self.assertIn("版本 2 不受支持", cap["degraded"]["version"])
        self.assertFalse(providers.supports_capability("future_caps", "ask", value="native"))
        self.assertIn(
            "版本 2 不受支持",
            providers.capability_reason("future_caps", "ask", value="native"),
        )
        weird = self.capability_plugin(
            pid="weird_caps",
            tools=True,
            mcp=True,
            capabilities={
                "version": 1,
                "instructions": "developer",
                "ask": "telepathy",
                "telepathy": True,
            },
        )
        providers.register(weird)
        cap = providers.capabilities("weird_caps")
        self.assertEqual(cap["instructions"], "developer")
        self.assertEqual(cap["ask"], "queue")
        self.assertIn("未知能力 telepathy", cap["degraded"]["telepathy"])
        self.assertIn("无法识别", cap["degraded"]["ask"])
        self.assertIn("未知能力", providers.capability_reason("weird_caps", "telepathy"))

    def test_capability_combinations_drive_legacy_entry_points(self):
        combined = self.capability_plugin(
            pid="combo_caps",
            capabilities={
                "version": 1,
                "instructions": "developer",
                "ask": "queue",
                "internal_tools": "mcp",
                "task_channel": "structured",
                "attachments": "files",
                "resume": True,
                "steering": False,
            },
        )
        providers.register(combined)
        adapter = providers.get("combo_caps")
        self.assertTrue(adapter.tools)
        self.assertTrue(adapter.mcp)
        self.assertTrue(adapter.resume)
        self.assertFalse(adapter.steering)
        self.assertFalse(adapter.images)
        row = providers.catalog()[-1]
        self.assertEqual(row["capabilities"]["attachments"], "files")
        self.assertIs(row["capabilities"]["steering"], False)
        self.assertEqual(row["capabilities"]["degraded"], {})
        self.assertTrue(providers.supports_capability("combo_caps", "task_channel", value="structured"))
        self.assertFalse(providers.supports_capability("combo_caps", "attachments", value="images"))
        self.assertIn(
            "files",
            providers.capability_reason("combo_caps", "attachments", value="images"),
        )

    def test_capability_degradation_never_echoes_sensitive_configuration(self):
        secret = "synthetic-secret-value"
        leaky = self.capability_plugin(
            pid="secret_caps",
            capabilities={
                "version": 1,
                "ask": secret,
                "apiKey": secret,
                "sk-" + secret: True,
            },
        )
        versioned = self.capability_plugin(pid="secret_version", capabilities={"version": secret})
        providers.register(leaky)
        providers.register(versioned)
        payload = json.dumps(providers.catalog())
        self.assertNotIn(secret, payload)
        cap = providers.capabilities("secret_caps")
        self.assertIn("无法识别", cap["degraded"]["ask"])
        self.assertIn("未知能力", cap["degraded"]["apiKey"])
        self.assertIn("未知能力", cap["degraded"]["未知字段"])
        version_cap = providers.capabilities("secret_version")
        self.assertIn("无法识别", version_cap["degraded"]["version"])


if __name__ == "__main__":
    unittest.main()
