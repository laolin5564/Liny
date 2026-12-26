"""Offline checks for the Grok Build subscription window, including old prompt-based builds."""

import json
import os
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import quota_grok as grok

OLD_HELP = """Usage: grok [OPTIONS] [PROMPT] [COMMAND]
Commands:
  agent      Runs a command
             usage is shown after a turn
  models     List available models
Examples:
  usage --json
"""
NEW_HELP = """Usage: grok [options] [command]
Commands:
  models         List available models
  usage [options]  Print your plan's usage limit
"""


class GrokQuotaTests(unittest.TestCase):
    def invoke(self, help_text, expected=None, output="", code=0):
        replies = [(0, help_text.encode()), (code, output.encode())]
        with patch.object(grok.cli, "_binary", return_value="/test/grok"), patch.object(
            grok.cli, "_execute", side_effect=replies
        ) as execute:
            result = grok.read()
        calls = [["/test/grok", "--help"]]
        if expected is not None:
            calls.append(["/test/grok", *expected])
        self.assertEqual([call.args[0] for call in execute.call_args_list], calls)
        self.assertNotIn("personal", json.dumps(result))
        return result

    def usage(self, output, code=0):
        return self.invoke(NEW_HELP, ["usage", "--json"], output, code)

    def test_old_cli_exit_zero_without_auth(self):
        result = self.invoke(OLD_HELP, ["models"], "Not authenticated. personal", 0)
        self.assertEqual(result["status"], "login")
        self.assertIn("不支持", result["message"])
        self.assertEqual(result["windows"], [])
        signed_in = self.invoke(OLD_HELP, ["models"], "grok-test (default)")
        self.assertEqual(signed_in["status"], "unsupported")

    def test_no_usage_subcommand_never_passes_a_prompt(self):
        for text in (
            "Usage: grok [PROMPT]\n  usage --json",
            "Commands:\n  usage-stats  Get usage\n  model-status\n",
            "Commands:\n  agent   Start a session\n    usage   optional text",
            "Commands:\n  agent\nExamples:\n  usage --json",
            "",
        ):
            self.assertEqual(self.invoke(text)["status"], "unsupported")

    def test_weekly_quota_and_reset(self):
        result = self.usage(
            "diagnostic\n"
            + json.dumps(
                {
                    "status": "ok",
                    "plan": "personal",
                    "period": "weekly",
                    "usedPercent": 4.107,
                    "resetsAt": "2026-01-01T08:00:00.321+08:00",
                }
            )
        )
        self.assertEqual(result["status"], "ok")
        self.assertEqual(
            result["windows"],
            [{"label": "每周", "remaining": 95.89, "resetsAt": 1767225600}],
        )

    def test_monthly_and_unknown_windows(self):
        result = self.usage('{"status":"ok","period":"monthly","usedPercent":100}')
        self.assertEqual(result["windows"], [{"label": "每月", "remaining": 0}])
        result = self.usage('{"status":"ok","usedPercent":0,"resetsAt":"bad"}')
        self.assertEqual(result["windows"], [{"label": "订阅额度", "remaining": 100}])
        result = self.usage('{"status":"ok","remainingRequests":6}')
        self.assertEqual(
            result["windows"], [{"label": "订阅额度", "detail": "剩余 6 次"}]
        )

    def test_no_quota_from_session_token_totals_or_invalid_payloads(self):
        for used in (None, -1, True, "23", float("nan"), float("inf"), 101):
            raw = json.dumps({"status": "ok", "usedPercent": used, "inputTokens": 99})
            self.assertEqual(self.usage(raw)["status"], "unavailable")
        for raw in ('{"status":"error","usedPercent":35}', '{"partial":', "personal"):
            self.assertEqual(self.usage(raw)["status"], "unavailable")

    def test_diagnostics_do_not_fall_back_to_chat(self):
        self.assertEqual(self.usage("personal invalid_grant", 1)["status"], "login")
        self.assertEqual(self.usage("personal timeout", 2)["status"], "unavailable")
        for raw in (
            "Error: grok usage can’t show your plan’s usage here yet. Run /usage inside grok instead.",
            "unrecognized subcommand 'usage'",
        ):
            self.assertEqual(self.usage(raw, 1)["status"], "unsupported")
        with patch.object(
            grok.cli, "_binary", side_effect=grok.cli.PublicError("personal")
        ):
            self.assertEqual(grok.read()["status"], "missing")
        with patch.object(grok.cli, "_binary", return_value="/test/grok"), patch.object(
            grok.cli, "_execute", side_effect=grok.cli.PublicError("personal")
        ):
            self.assertEqual(grok.read()["status"], "unavailable")

    def test_real_subprocess_isolation_with_synthetic_executable(self):
        with TemporaryDirectory() as folder, patch.dict(
            os.environ, HOME=folder, GROK_API_KEY="personal", XAI_API_KEY="personal"
        ):
            exe = Path(folder) / ".local/bin/grok"
            exe.parent.mkdir(parents=True)
            exe.write_text(
                """#!/bin/sh
test -z "$GROK_API_KEY$XAI_API_KEY" || exit 9
case "$*" in
--help) printf 'Commands:\\n  usage   Query plan\\n' ;;
'usage --json') printf '{"status":"ok","usedPercent":39}' ;;
*) exit 7 ;;
esac
"""
            )
            exe.chmod(0o700)
            self.assertEqual(
                grok.read()["windows"], [{"label": "订阅额度", "remaining": 61}]
            )


if __name__ == "__main__":
    unittest.main()
