"""Only fake metadata and executables. No browser, real account or network access."""

from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import provider_cli as cli
import quota

MARKER = "PRIVATE_ACCOUNT"
GROK = "Commands:\n  models  List models\n  login  Sign in\n"
GROK_MODELS = "Default model: grok-build\n  * grok-build (default)\n"
AGY_MODELS = "gemini-test Gemini Test"
AGY_HELP = "Options:\n  --status    Check login"
CODEX_MODELS = [{"id": "codex-test", "alias": "", "title": "Test", "efforts": []}]


class ClientProbeTests(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self.enterContext(patch.object(cli, "_binary", return_value="/unused/fake"))
        self.enterContext(patch.object(cli, "_codex_models", return_value=CODEX_MODELS))
        self.rpc = self.enterContext(
            patch.object(quota, "_rpc_account", return_value={})
        )
        # A regression in the probe must fail, never fall through to a real CLI.
        self.enterContext(
            patch.object(
                cli.subprocess,
                "Popen",
                side_effect=AssertionError("unexpected command"),
            )
        )

    def probe(self, provider, mapping):
        def reply(exe, args, cancelled, **kwargs):
            self.assertEqual(exe, "/unused/fake")
            action = " ".join(args)
            self.calls.append(action)
            if action == "--version":
                return 0, "fixture 3.0.1"
            result = mapping[action]
            if isinstance(result, Exception):
                raise result
            return result if isinstance(result, tuple) else (0, result)

        with patch.object(cli, "_check", side_effect=reply):
            report = cli.probe(provider)
        self.assertNotIn(MARKER, json.dumps(report))
        return report

    def test_codex_login_and_supported_account_types(self):
        for account, state, available, plan in (
            (
                {"type": "chatgpt", "planType": "plus", "email": MARKER},
                "official",
                True,
                "Plus",
            ),
            ({"type": "chatgpt", "planType": "promax"}, "official", True, "ProMax"),
            ({"type": "chatgpt", "planType": MARKER}, "official", True, ""),
            ({"type": "apiKey"}, "key", False, ""),
            ({"type": "amazonBedrock"}, "unknown", False, ""),
            (None, "signedOut", False, ""),
        ):
            with self.subTest(account=account):
                self.rpc.return_value = {"result": {"account": account}}
                r = self.probe(
                    "codex", {"login status": "Logged in using ChatGPT: " + MARKER}
                )
                self.assertEqual(
                    (r["authState"], r["available"], r["plan"]),
                    (state, available, plan),
                )
                self.assertEqual(self.rpc.call_args.args[1], "account/read")
                self.assertFalse(self.rpc.call_args.kwargs["refreshToken"])

    def test_codex_recognizes_older_status_and_falls_back_to_readonly_rpc(self):
        self.rpc.side_effect = TimeoutError
        r = self.probe("codex", {"login status": "Logged in via ChatGPT"})
        self.assertEqual((r["authState"], r["plan"]), ("official", ""))
        self.rpc.side_effect = None
        self.rpc.return_value = {
            "result": {"account": {"type": "chatgpt", "planType": "pro"}}
        }
        r = self.probe("codex", {"login status": (2, "unknown command")})
        self.assertEqual((r["authState"], r["plan"]), ("official", "Pro"))
        self.rpc.return_value = {"error": {"message": MARKER}}
        r = self.probe("codex", {"login status": (2, "unknown command")})
        self.assertFalse(r["available"])
        self.assertEqual(r["authState"], "unknown")

    def test_codex_key_or_signed_out_cannot_be_masked_by_an_old_catalog(self):
        for text, state in [
            ("Logged in using an API key: " + MARKER, "key"),
            ("Not logged in", "signedOut"),
        ]:
            r = self.probe("codex", {"login status": text})
            self.assertEqual(r["authState"], state)
            self.assertFalse(r["available"])
            self.assertFalse(r["models"])
        self.rpc.assert_not_called()

    def test_legacy_grok_does_not_invent_a_subscription_or_send_a_prompt(self):
        r = self.probe(
            "grok",
            {"--help": GROK + "Examples:\n  usage --json", "models": GROK_MODELS},
        )
        self.assertTrue(r["available"])
        self.assertEqual(r["authState"], "unknown")
        self.assertEqual(self.calls, ["--version", "--help", "models"])
        self.calls.clear()
        r = self.probe("grok", {"--help": "Usage: grok PROMPT\nExamples:\n  models"})
        self.assertFalse(r["available"])
        self.assertEqual(self.calls, ["--version", "--help"])

    def test_grok_zero_exit_with_expired_session_beats_bundled_models(self):
        r = self.probe(
            "grok",
            {
                "--help": GROK,
                "models": "You are not authenticated. Token expired "
                + MARKER
                + "\n"
                + GROK_MODELS,
            },
        )
        self.assertEqual(r["authState"], "signedOut")
        self.assertFalse(r["available"])
        self.assertEqual(r["models"], [])

    def test_grok_account_and_usage_signal(self):
        commands = GROK + "  usage  Print plan usage\n"
        raw = json.dumps(
            {"status": "ok", "plan": "SuperGrok", "usedPercent": 30, "email": MARKER}
        )
        r = self.probe(
            "grok", {"--help": commands, "usage --json": raw, "models": GROK_MODELS}
        )
        self.assertEqual((r["authState"], r["plan"]), ("official", "SuperGrok"))
        for data, expected in [
            ({"authMethod": "apiKey"}, "key"),
            ({"authenticated": False, "usedPercent": 0}, "signedOut"),
        ]:
            r = self.probe(
                "grok", {"--help": commands, "usage --json": json.dumps(data)}
            )
            self.assertEqual(r["authState"], expected)
            self.assertFalse(r["available"])
        r = self.probe(
            "grok",
            {"--help": commands, "usage --json": "malformed", "models": GROK_MODELS},
        )
        self.assertEqual((r["authState"], r["plan"]), ("unknown", ""))
        r = self.probe(
            "grok",
            {
                "--help": commands,
                "usage --json": cli._StatusTimeout(b""),
                "models": GROK_MODELS,
            },
        )
        self.assertEqual(r["authState"], "unknown")
        self.assertTrue(r["available"])
        r = self.probe(
            "grok", {"--help": GROK, "models": "Logged in using OAuth\n" + GROK_MODELS}
        )
        self.assertEqual(r["authState"], "official")

    def test_grok_explicit_auth_status_only_when_advertised(self):
        mapping = {
            "--help": GROK + "  auth  Manage authentication",
            "auth --help": "Commands:\n  status  Show status",
            "models": GROK_MODELS,
        }
        for status, expected in (
            ("Auth: OAuth", "official"),
            (
                '{"authenticated":true,"authMethod":"oauth","email":"PRIVATE_ACCOUNT"}',
                "official",
            ),
            ("Auth: API key " + MARKER, "key"),
            ("Not authenticated", "signedOut"),
            ("Use grok login --oauth to authenticate", "unknown"),
        ):
            with self.subTest(status=status):
                r = self.probe("grok", mapping | {"auth status": status})
                self.assertEqual(r["authState"], expected)
                self.assertEqual(r["available"], expected in ("official", "unknown"))
        self.calls.clear()
        r = self.probe("grok", mapping | {"auth --help": "Examples:\n  status"})
        self.assertNotIn("auth status", self.calls)
        self.assertEqual(r["authState"], "unknown")

    def test_agy_login_status_does_not_rely_on_model_catalog(self):
        mapping = {
            "login --help": AGY_HELP,
            "login --status": "Signed in as " + MARKER,
            "models": AGY_MODELS,
        }
        r = self.probe("agy", mapping)
        self.assertEqual(
            (r["authState"], r["message"]), ("official", "Google 账号已登录。")
        )
        r = self.probe("agy", mapping | {"models": (1, "connection reset")})
        self.assertFalse(r["available"])
        self.assertEqual(r["authState"], "official")
        self.assertIn("已登录", r["message"])
        for result in ((1, "Not signed in"), (0, "Signed out")):
            r = self.probe("agy", mapping | {"login --status": result})
            self.assertFalse(r["available"])
            self.assertEqual(r["authState"], "signedOut")
        r = self.probe("agy", mapping | {"login --status": "Gemini API key " + MARKER})
        self.assertFalse(r["available"])
        self.assertEqual(r["authState"], "key")
        self.calls.clear()
        r = self.probe("agy", {"login --help": "--no-browser", "models": AGY_MODELS})
        self.assertEqual(r["authState"], "unknown")
        self.assertEqual(self.calls, ["--version", "login --help", "models"])

    def test_agy_status_distinguishes_account_from_help_and_connection_errors(self):
        mapping = {"login --help": AGY_HELP, "models": AGY_MODELS}
        for result, state in (
            ("Logged in with Google", "official"),
            ("Usage: agy login [flags]\n" + AGY_HELP, "unknown"),
            ("Usage:\n  agy login\nRun agy login --status", "unknown"),
            ("", "unknown"),
            ((1, "getaddrinfo ENOTFOUND " + MARKER), "unknown"),
            ((1, "DNS lookup failed: EAI_AGAIN"), "unknown"),
            ((1, "Authentication failed: network error. Run agy login"), "unknown"),
            ((1, "HTTP 401: timeout"), "signedOut"),
        ):
            with self.subTest(result=result):
                report = self.probe("agy", mapping | {"login --status": result})
                self.assertEqual(report["authState"], state)
                self.assertEqual(report["available"], state != "signedOut")

    def test_agy_catalog_network_errors_keep_confirmed_login(self):
        mapping = {"login --help": AGY_HELP, "login --status": "Signed in as " + MARKER}
        for error in ("getaddrinfo ENOTFOUND", "DNS lookup failed", "ECONNRESET"):
            with self.subTest(error=error):
                reply = (1, error + ". Run agy login")
                report = self.probe("agy", mapping | {"models": reply})
                self.assertFalse(report["available"])
                self.assertEqual(report["authState"], "official")
                self.assertIn("网络", report["message"])


class ExecutableTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(
            patch.dict(os.environ, HOME=str(self.home), PATH=".:relative/path:/usr/bin")
        )
        self.enterContext(
            patch.object(
                cli.subprocess,
                "Popen",
                side_effect=AssertionError("unexpected command"),
            )
        )

    def command(self, name):
        path = self.home / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch(mode=0o700)
        return path

    def test_grok_native_installer_and_current_codex_standalone(self):
        grok = self.command(".grok/bin/grok")
        codex = self.command(".codex/packages/standalone/current/bin/codex")
        self.assertEqual(cli._binary("grok"), str(grok))
        self.assertEqual(cli._binary("codex"), str(codex))
        self.assertTrue(
            all(Path(s).is_absolute() for s in cli._path().split(os.pathsep))
        )
        preferred = self.command(".local/bin/codex")
        self.assertEqual(cli._binary("codex"), str(preferred))

    def test_macos_bundles_find_cli_only(self):
        with patch.object(cli.shutil, "which", return_value=None):
            for provider, app, entry in (
                ("codex", "ChatGPT", "codex-cli/bin/codex"),
                ("agy", "Antigravity", "bin/agy"),
                ("grok", "Grok", "bin/grok"),
            ):
                path = self.command(
                    f"Applications/{app}.app/Contents/Resources/{entry}"
                )
                self.assertEqual(cli._binary(provider), str(path))

    def test_installed_gui_does_not_imply_login(self):
        self.command("Applications/ChatGPT.app/Contents/MacOS/ChatGPT")
        with patch.object(cli.shutil, "which", return_value=None), patch.object(
            Path, "is_file", return_value=False
        ):
            r = cli.probe("codex")
        self.assertFalse(r["available"])
        self.assertEqual(r["authState"], "missing")
        self.assertIn("桌面应用", r["message"])


if __name__ == "__main__":
    unittest.main()
