"""All quota tests use disposable models of the local, signed-in CLI protocols."""

import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import engine
import quota


class QuotaTests(unittest.TestCase):
    def test_slow_gemini_preflight_keeps_cancellation(self):
        cancelled = Mock(return_value=False)
        with patch.object(
            quota.cli, "_execute", return_value=(0, b"gemini-test Test\n")
        ) as check:
            rows = quota.cli._account("agy", "agy", cancelled)
        self.assertEqual(rows[0]["id"], "gemini-test")
        self.assertIs(check.call_args.args[2], cancelled)
        self.assertEqual(check.call_args.kwargs["timeout"], 30)

    def test_codex_windows_not_assumed_by_position(self):
        row = {"usedPercent": 24, "windowDurationMins": 10080, "resetsAt": 1798844352}
        week = {"primary": row, "limitId": "codex", "secondary": None}
        five = {"usedPercent": 100, "windowDurationMins": 300}
        extra = {
            "primary": five,
            "secondary": {"usedPercent": 0, "windowDurationMins": 1440},
        }
        response = {
            "result": {
                "rateLimits": week,
                "rateLimitsByLimitId": {"codex": week, "spark": extra},
                "accountId": "PRIVATE",
            }
        }
        result = quota._codex_response(response)
        self.assertEqual(result["status"], "ok")
        self.assertEqual(
            result["windows"],
            [
                {"label": "每周", "remaining": 76, "resetsAt": 1798844352},
                {"label": "spark · 5 小时", "remaining": 0},
                {"label": "spark · 1 天", "remaining": 100},
            ],
        )
        self.assertNotIn("PRIVATE", str(result))

    def test_codex_no_login_or_data(self):
        for text, state in (
            ("401", "login"),
            ("429", "limited"),
            ("unknown", "unavailable"),
        ):
            result = quota._codex_response({"error": {"message": text + " PRIVATE"}})
            self.assertEqual(result["status"], state)
            self.assertNotIn("PRIVATE", str(result))
        self.assertEqual(quota._codex_response({"result": {}})["status"], "unavailable")
        self.assertIsNone(quota._window("test", -1, 0))
        self.assertIsNone(quota._window("test", 102, None))
        self.assertIsNone(quota._window("test", True, "2026-12-26T08:00:00"))
        self.assertEqual(
            quota._window("a", None, 1234), {"label": "a", "resetsAt": 1234}
        )

    def test_codex_jsonrpc_no_model_turn(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "fake-codex"
            path.write_text(
                "#!" + sys.executable + "\n"
                "import json, sys\n"
                "assert sys.argv[1:] == ['app-server','--listen','stdio://']\n"
                "for method in ['initialize','initialized','account/rateLimits/read']:\n"
                "    request = json.loads(input())\n"
                "    assert request['method'] == method\n"
                "    if 'id' in request:\n"
                "        print('banner',flush=True)\n"
                "        print(json.dumps({'method':'event','params':{'accountId':'PRIVATE'}}), flush=True)\n"
                "        print(json.dumps({'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':35}}}}),flush=True)\n"
            )
            path.chmod(0o700)
            with patch.object(quota.cli, "_binary", return_value=str(path)):
                row = quota.read("codex", Mock())
            self.assertEqual(row["windows"], [{"label": "主额度", "remaining": 65}])
            self.assertNotIn("PRIVATE", str(row))

    def test_claude_timestamp_and_provider_error(self):
        transport = Mock()
        transport._call.return_value = (
            b"ok \n"
            + json.dumps(
                {
                    "windows": [
                        {
                            "window": "five_hour",
                            "used": 10,
                            "reset": "2026-12-26T08:00:00Z",
                        },
                        {"window": "seven_day", "used": 2.1},
                        {"window": "model:Fable", "used": 0},
                        {"window": "account", "used": 10, "value": "PRIVATE"},
                    ],
                }
            ).encode()
        )
        result = quota.read("claude", transport)
        self.assertEqual(
            result["windows"][0],
            {"label": "5 小时", "remaining": 90, "resetsAt": 1798272000},
        )
        self.assertEqual(
            result["windows"][1:],
            [
                {"label": "每周", "remaining": 97.9},
                {"label": "Fable", "remaining": 100},
            ],
        )
        self.assertNotIn("PRIVATE", str(result))
        self.assertEqual(transport._call.call_args.args[0], "quota")
        transport._call.return_value = b"no_login \n"
        self.assertEqual(quota.read("claude", transport)["status"], "login")
        transport._call.side_effect = RuntimeError("PRIVATE")
        failure = quota.read("claude", transport)
        self.assertEqual(failure["status"], "unavailable")
        self.assertNotIn("PRIVATE", str(failure))

    def test_engine_independent_queries(self):
        with tempfile.TemporaryDirectory() as tmp:
            arrived = threading.Event()
            events = []

            def receive(event):
                events.append(event)
                arrived.set()

            service = engine.Engine(Path(tmp), Mock(), receive)
            with patch.object(
                quota, "read", return_value={"provider": "codex", "status": "ok"}
            ) as read:
                service.command({"op": "quota", "provider": "unknown"})
                self.assertFalse(read.called)
                service.command({"op": "quota", "provider": "codex"})
                self.assertTrue(arrived.wait(2))
                self.assertEqual(
                    events, [{"kind": "quota", "quota": read.return_value}]
                )
                self.assertEqual(service.turns, {})
