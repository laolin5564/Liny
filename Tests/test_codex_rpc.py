"""Offline integration of approval IPC, worker journals and app-server callbacks."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from uuid import uuid4
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import codex_rpc
import engine
from provider_stream import PublicError, Stream


class CodexProtocolTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.project = self.root / "project"
        self.project.mkdir()
        self.store = self.root / "store"
        self.client = engine.Engine(self.store, None, lambda event: None)
        self.jid = uuid4().hex
        self.msg = dict(
            jid=self.jid,
            sid=uuid4().hex,
            project=str(self.project),
            prompt="demo",
            provider="codex",
            mode="agent",
        )
        self.t = engine.new_turn(self.msg, self.store)
        self.t.update(phase="run", _step="poll")
        self.client.turns[self.jid] = self.t
        self.stage = self.client.stage(self.t)
        self.work = self.stage / ".local"
        self.work.mkdir(parents=True)
        engine.atomic_json(
            self.stage / ".local.json", dict(provider="codex", state="running")
        )
        self.enterContext(patch("localrun._alive", return_value=True))
        self.frames = []
        self.stream = Stream("codex", "", "", self.emit)
        self.rpc = codex_rpc.Session(
            self.stream, self.project, self.stage, {"codexAccess": "ask"}, "demo", []
        )
        self.rpc.outgoing.clear()
        self.thread = str(uuid4())
        self.stream._init(self.thread, "demo")

    def emit(self, frame):
        self.frames.append(frame)
        if frame["type"] == "codexApproval":
            self.client.update(self.t, codexApproval=frame["card"])

    def request(self, rid):
        self.rpc.event(
            dict(
                method="item/commandExecution/requestApproval",
                id=rid,
                params=dict(
                    threadId=self.thread,
                    itemId="same",
                    command="echo demo",
                    availableDecisions=["accept", "decline", "cancel"],
                ),
            )
        )

    def reply(self, card, choice):
        self.client.command(
            dict(op="codexApproval", jid=self.jid, requestId=card["id"], choice=choice)
        )

    def test_defaults_and_validation(self):
        self.assertEqual(self.t["codexAccess"], "full")
        self.assertNotIn(
            "codexAccess", engine.new_turn(dict(self.msg, provider="agy"), self.store)
        )
        for bad in ("read", "danger-full-access", "", None):
            with self.assertRaises(ValueError):
                engine.new_turn(dict(self.msg, codexAccess=bad), self.store)
            with self.assertRaises(PublicError):
                codex_rpc.policy(bad)

    def test_resume_replay_does_not_double_count_or_show_previous_turn(self):
        def event(turn, method="thread/tokenUsage/updated"):
            self.rpc.event(
                dict(
                    method=method,
                    params=dict(
                        threadId=self.thread,
                        turnId=turn,
                        tokenUsage=dict(
                            last=dict(inputTokens=11), total=dict(inputTokens=99)
                        ),
                        itemId="key",
                        delta="old",
                    ),
                )
            )

        event("old")
        event("old", "item/agentMessage/delta")
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="current"))))
        event("old")
        event("current")
        self.assertEqual(self.rpc.usage["inputTokens"], 11)
        self.assertFalse(self.stream.texts)

    def test_two_requests_restore_with_one_decision_each_and_no_stale_approval(self):
        self.request(7)
        self.request("second")
        card = self.t["codexApproval"]
        # Simulate an engine restart while the detached Codex worker is waiting.
        self.client = engine.Engine(self.store, None, lambda event: None)
        with patch.object(self.client, "kick"):
            self.client.restore()
        self.t = self.client.turns[self.jid]
        self.assertEqual(self.t["codexApproval"], card)
        with self.assertRaises(ValueError):
            self.reply(card, "session")
        self.reply(card, "decline")
        self.reply(card, "accept")
        self.rpc.decision()
        second = self.t["codexApproval"]
        self.assertNotEqual(second["id"], card["id"])
        self.reply(card, "accept")
        self.rpc.decision()
        self.assertEqual(self.t["codexApproval"], second)
        self.reply(second, "accept")
        self.rpc.decision()
        self.assertIsNone(self.t["codexApproval"])
        self.assertEqual(
            [json.loads(line) for line in self.rpc.outgoing.splitlines()],
            [
                {"id": 7, "result": {"decision": "decline"}},
                {"id": "second", "result": {"decision": "accept"}},
            ],
        )

    def test_resolved_request_stop_and_unsupported_interactions(self):
        self.request(11)
        old = self.t["codexApproval"]
        self.rpc.event(dict(method="serverRequest/resolved", params={"requestId": 11}))
        self.reply(old, "accept")
        self.assertFalse(self.rpc.pending)
        self.assertFalse(list(self.work.glob("decision-*")))
        self.rpc.event(dict(id="unknown", method="not/a/method", params={}))
        self.assertEqual(json.loads(self.rpc.outgoing)["error"]["code"], -32601)
        self.request(12)
        self.client.update(self.t, "stopping")
        self.assertNotIn("codexApproval", self.t)

    def test_native_cancel_is_a_user_stop(self):
        self.rpc.turn_id = "current"
        self.request(13)
        self.reply(self.t["codexApproval"], "cancel")
        self.rpc.decision()
        self.assertEqual(
            json.loads(self.rpc.outgoing)["result"], {"decision": "cancel"}
        )
        self.rpc.event(
            dict(
                method="turn/completed",
                params=dict(
                    threadId=self.thread, turn=dict(id="current", status="interrupted")
                ),
            )
        )
        self.assertTrue((self.work / "cancel").exists())
        self.assertTrue(self.rpc.done)
        self.assertFalse(self.stream.result)

    def test_inbox_does_not_ack_a_different_decision_or_a_stopped_worker(self):
        events = []
        self.client.publish = events.append
        self.request(22)
        card = self.t["codexApproval"]
        self.reply(card, "decline")
        self.client.command(dict(op="answerQuestion", jid=self.jid, id=card["id"],
                                 requestID="second", ticket="reply", choice="accept"))
        self.assertEqual(events[-1]["kind"], "answerReceipt")
        self.assertTrue(events[-1]["message"])
        self.assertEqual(json.loads((self.work / ("decision-" + card["id"])).read_bytes()), "decline")
        self.rpc.decision()
        self.request(23)
        card = self.t["codexApproval"]
        engine.atomic_json(self.stage / ".local.json", dict(provider="codex", state="cancelled"))
        self.client.command(dict(op="answerQuestion", jid=self.jid, id=card["id"],
                                 requestID="third", ticket="second", choice="accept"))
        self.assertTrue(events[-1]["message"])
        self.assertFalse((self.work / ("decision-" + card["id"])).exists())


if __name__ == "__main__":
    unittest.main()
