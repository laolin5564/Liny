"""Offline reply tests with a synthetic agy and isolated Liny store."""

import json
import os
import sys
import unittest
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import provider_cli as cli

FAKE = r"""
import json, sys, time, uuid
from pathlib import Path
home = Path.home()
case = json.loads((home / "case").read_text())
args = sys.argv[1:]
if args == ["--version"]:
    print("agy 1.0.0")
    sys.exit()
if args == ["models"]:
    print(case["catalog"], file=sys.stderr, flush=True)
    if case["hang"]:
        time.sleep(60)
    sys.exit(case["code"])
model = args[args.index("--model") + 1]
with (home / "sent").open("a") as log:
    print(model, file=log)
assert json.loads(sys.stdin.read())["event"] == "user"
sid = str(uuid.uuid4())
print(json.dumps(dict(event="init", conversation_id=sid, init=dict(model=model))))
if case["fail"]:
    print(json.dumps(dict(event="error", error="private-diagnostic")))
    sys.exit(1)
print(json.dumps(dict(event="result", result=dict(status="SUCCESS",
    conversation_id=sid, response="OK"))))
"""


class AgyReplyTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.stage = self.root / "Runs" / uuid.uuid4().hex
        self.workspace = self.root / "project"
        self.workspace.mkdir()
        self.library = self.root / "Library.json"
        exe = self.root / ".local/bin/agy"
        exe.parent.mkdir(parents=True)
        exe.write_text("#!" + sys.executable + "\n" + FAKE)
        exe.chmod(0o700)
        env = patch.dict(os.environ, HOME=str(self.root))
        env.start()
        self.addCleanup(env.stop)
        self.events = []
        self.case()

    def case(self, catalog="context deadline exceeded", code=1, hang=False, fail=False):
        (self.root / "case").write_text(
            json.dumps(dict(catalog=catalog, code=code, hang=hang, fail=fail))
        )

    def cache(self, default="gemini-cached", title="Gemini Cached"):
        agent = dict(
            id="agy",
            defaultModel=default,
            models=[dict(id="gemini-cached", title=title)],
        )
        self.library.write_text(json.dumps(dict(agents=[dict(id="codex"), agent])))

    def sent(self):
        log = self.root / "sent"
        return log.read_text().splitlines() if log.exists() else []

    def send(self, model="", cancelled=lambda: False):
        cli.run(
            self.workspace,
            self.stage,
            dict(message=dict(content=[dict(type="text", text="OK")])),
            dict(provider="agy", model=model, mode="ask"),
            self.events.append,
            cancelled,
        )

    def short_timeout(self):
        check = cli._check

        def quick(exe, args, cancelled, **kwargs):
            if args == ["models"]:
                self.assertEqual(kwargs["timeout"], 30)
                kwargs["timeout"] = 0.4
            return check(exe, args, cancelled, **kwargs)

        return patch.object(cli, "_check", quick)

    def test_hung_models_uses_last_default_once_and_delivers_text(self):
        self.cache()
        self.case("", hang=True)
        with self.short_timeout():
            self.send()
        self.assertEqual(self.sent(), ["gemini-cached"])
        self.assertEqual(self.events[1]["message"]["content"][0]["text"], "OK")
        self.assertEqual(self.events[-1]["type"], "result")

    def test_network_error_uses_explicit_gemini_without_cache(self):
        self.send("gemini-selected")
        self.assertEqual(self.sent(), ["gemini-selected"])
        self.assertEqual(self.events[0]["model"], "gemini-selected")

    def test_probe_remains_live_and_successful_list_wins_over_cache(self):
        self.cache()
        self.assertFalse(cli.probe("agy")["available"])
        self.case("gemini-new Gemini New", code=0)
        with self.assertRaisesRegex(cli.PublicError, "不可用"):
            self.send("gemini-cached")
        self.send()
        self.assertEqual(self.sent(), ["gemini-new"])

    def test_login_error_even_if_cli_then_hangs(self):
        self.cache()
        self.case("Please run agy login. private-diagnostic", hang=True)
        with self.short_timeout(), self.assertRaisesRegex(
            cli.PublicError, "登录 Google"
        ):
            self.send("gemini-selected")
        self.assertEqual(self.sent(), [])

    def test_login_denial_unknown_failure_and_empty_result_never_fall_back(self):
        self.cache()
        for raw, code in [
            ("unauthenticated: timeout", 1),
            ("HTTP 401: timeout", 1),
            ("agy login required", 0),
            ("private-diagnostic", 1),
            ("claude-other Claude Other", 0),
        ]:
            self.case(raw, code)
            with self.subTest(raw=raw), self.assertRaises(cli.PublicError) as error:
                self.send("gemini-selected")
            self.assertNotIn("private-diagnostic", str(error.exception))
        self.assertEqual(self.sent(), [])

    def test_missing_invalid_or_non_gemini_default_is_never_guessed(self):
        for default, title in [
            ("gemini-missing", "Gemini"),
            ("claude-test", "Claude"),
            ("gemini-cached", "Claude"),
        ]:
            self.cache(default, title)
            with self.assertRaisesRegex(cli.PublicError, "未发送"):
                self.send()
        self.library.write_text("{")
        with self.assertRaisesRegex(cli.PublicError, "未发送"):
            self.send()
        self.library.unlink()
        with self.assertRaisesRegex(cli.PublicError, "未发送"):
            self.send()
        self.assertEqual(self.sent(), [])

    def test_cancellation_during_catalog_failure_does_not_send(self):
        stopped = False

        def stop(*args, **kwargs):
            nonlocal stopped
            stopped = True
            return 1, "network is unreachable"

        with patch.object(cli, "_check", stop):
            self.send("gemini-selected", lambda: stopped)
        self.assertEqual(self.sent(), [])
        self.assertEqual(self.events, [])

    def test_model_failure_after_fallback_is_not_retried(self):
        self.cache()
        self.case("connection reset by peer", fail=True)
        with self.assertRaisesRegex(cli.PublicError, "执行失败"):
            self.send("gemini-selected")
        self.assertEqual(self.sent(), ["gemini-selected"])
        self.assertNotIn("private-diagnostic", json.dumps(self.events))
