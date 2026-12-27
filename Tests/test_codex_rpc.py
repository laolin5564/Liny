"""Offline integration of approval IPC, worker journals and app-server callbacks."""

import json
from pathlib import Path
import socket
import sys
import tempfile
from types import SimpleNamespace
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
        self.thread = str(uuid4())
        self.thread_result = dict(
            thread=dict(id=self.thread), model="demo", sandbox=dict(type="workspaceWrite"),
            approvalPolicy="on-request", approvalsReviewer="user",
        )
        self.rpc = self.session()
        self.rpc.event(dict(id=1, result={}))
        self.rpc.event(dict(id=2, result=self.thread_result))
        self.rpc.outgoing.clear()

    def session(self):
        return codex_rpc.Session(
            self.stream, self.project, self.stage, {"codexAccess": "ask"}, "demo", []
        )

    def emit(self, frame):
        self.frames.append(frame)
        if frame["type"] == "codexApproval":
            self.client.update(self.t, codexApproval=frame["card"])

    def request(self, rid, **scope):
        self.rpc.event(
            dict(
                method="item/commandExecution/requestApproval",
                id=rid,
                params=dict(
                    threadId=self.thread,
                    itemId="same",
                    command="echo demo",
                    availableDecisions=["accept", "decline", "cancel"],
                ) | scope,
            )
        )

    def notify(self, method, **params):
        self.rpc.event(dict(method=method, params=dict(threadId=self.thread) | params))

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

    def test_invalid_speed_and_rejected_fast_start_never_resubmit(self):
        for bad in ("false", 1, None):
            with self.assertRaises(PublicError):
                codex_rpc.Session(self.stream, self.project, self.stage, {"codexFast": bad}, "demo", [])
        rpc = codex_rpc.Session(
            self.stream, self.project, self.stage, {"codexFast": True, "codexAccess": "ask"}, "demo", []
        )
        rpc.event(dict(id=1, result={}))
        rpc.event(dict(id=2, result=self.thread_result))
        rpc.outgoing.clear()
        with self.assertRaisesRegex(PublicError, "快速模式"):
            rpc.event(dict(id=3, error=dict(code=-32602, message="private")))
        self.assertFalse(rpc.outgoing)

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

    def test_skipped_or_duplicate_startup_responses_cannot_bind_or_restart_the_turn(self):
        self.rpc = self.session()
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="bogus"))))
        self.rpc.event(dict(id=2, error=dict(code=-32602)))
        for rid, result in (
            (1, {}),
            (2, self.thread_result),
            (3, dict(turn=dict(id="current"))),
        ):
            if rid == 2:
                self.rpc.event(dict(id=3, error=dict(code=-32602)))
            self.rpc.event(dict(id=rid, result=result))
            self.rpc.event(dict(id=rid, result=result))
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="stale"))))
        self.rpc.event(dict(id=2, error=dict(code=-32602)))
        self.assertEqual(self.rpc.turn_id, "current")
        self.assertEqual(
            [json.loads(line)["method"] for line in self.rpc.outgoing.splitlines()],
            ["initialize", "initialized", "thread/start", "turn/start"],
        )

    def test_only_replay_early_events_for_the_acknowledged_turn(self):
        for turn in ("old", "current"):
            self.notify("turn/started", turn=dict(id=turn))
            self.notify("item/agentMessage/delta", itemId="message", delta=turn)
            self.notify("turn/completed", turn=dict(id=turn, status="completed"))
        self.assertFalse(self.rpc.done)
        self.assertFalse(self.stream.texts)
        self.assertIsNone(self.rpc.turn_id)
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="current"))))
        self.assertTrue(self.rpc.done)
        self.assertEqual(self.stream.texts, {"message": "current"})

    def test_start_error_never_publishes_provisional_content(self):
        self.notify("turn/started", turn=dict(id="old"))
        self.notify("item/agentMessage/delta", turnId="old", itemId="m", delta="old")
        with self.assertRaises(PublicError):
            self.rpc.event(dict(id=3, error=dict(code=-32602)))
        self.assertFalse(self.stream.texts)

    def test_approvals_and_resolutions_are_scoped_and_one_shot(self):
        self.request(7, turnId="old")
        self.request(8, turnId="current")
        self.assertFalse(self.rpc.pending)
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="current"))))
        self.request(9, turnId="old")
        self.request(10, threadId="elsewhere")
        self.notify("serverRequest/resolved", requestId=8, turnId="old")
        self.notify("serverRequest/resolved", threadId="elsewhere", requestId=8)
        self.assertEqual(list(self.rpc.pending), [8])
        self.notify("serverRequest/resolved", requestId=8)
        self.request(8, turnId="current")
        self.assertFalse(self.rpc.pending)

    def test_early_resolution_without_turn_id_closes_its_own_request(self):
        self.notify("turn/started", turn=dict(id="old"))
        self.request(7, turnId="current")
        self.notify("serverRequest/resolved", requestId=7)
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="current"))))
        self.assertFalse(self.rpc.pending)
        self.request(8)
        self.assertEqual(list(self.rpc.pending), [8])

    def test_only_deduplicate_usage_with_a_repeated_total(self):
        self.rpc.event(dict(id=3, result=dict(turn=dict(id="current"))))
        for total in (21, 21, 32, 21, None, None):
            usage = dict(last=dict(inputTokens=11))
            if total is not None:
                usage["total"] = dict(inputTokens=total)
            self.notify("thread/tokenUsage/updated", tokenUsage=usage)
        self.assertEqual(self.rpc.usage["inputTokens"], 44)

    def test_completion_recovers_full_messages_without_replaying_tools_or_duplicates(self):
        self.rpc.turn_id = "current"
        first = dict(type="agentMessage", id="first", text="already received")
        self.notify("item/completed", item=first)
        self.notify("item/agentMessage/delta", itemId="m", delta="hel")
        items = [
            first, dict(type="commandExecution", id="tool", command="echo demo"),
            dict(type="agentMessage", id="m", text="hello"),
            dict(type="agentMessage", id="n", text="world"),
        ]
        self.notify("turn/completed", turn=dict(id="current", status="completed", items=items))
        self.stream.finish(0)
        self.assertEqual(self.stream.texts, {"first": "already received", "m": "hello", "n": "world"})
        self.assertEqual([f["uuid"] for f in self.frames if f["type"] == "assistant"],
                         ["first", "m", "n"])
        self.assertEqual(self.frames[-1]["type"], "result")

    def run_completion(self, tail, *, padding=0, eof=True):
        self.rpc.turn_id = "current"
        self.rpc.steering = "pending"
        done = dict(method="turn/completed", params=dict(
            threadId=self.thread, turn=dict(id="current", status="completed")
        ))
        client, server = socket.socketpair()
        with client, server, patch.object(codex_rpc, "Session", return_value=self.rpc):
            server.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 131072)
            server.settimeout(1)
            server.sendall(json.dumps(done).encode().ljust(padding) + b"\n" + tail)
            if eof:
                server.shutdown(socket.SHUT_WR)
            codex_rpc.run(SimpleNamespace(stdin=server, stdout=client), self.stream,
                          self.project, self.stage, {}, "demo", [], lambda: False)
        self.assertTrue(self.rpc.done)
        self.assertEqual(self.stream.result["subtype"], "success")

    def test_completion_drains_in_flight_steer_reply_without_replaying_late_events(self):
        late = dict(method="item/agentMessage/delta", params=dict(
            threadId=self.thread, itemId="m", delta="late"
        ))
        self.run_completion(json.dumps(late).encode() + b'\n{"id":"steer-pending","result":{"turnId":"current"}}\n')
        self.assertFalse(self.stream.texts)
        self.assertEqual(self.frames[-1], dict(type="steer_ack", id="pending", accepted=True))

    def test_completion_drains_steer_reply_split_six_bytes_into_next_frame(self):
        self.run_completion(b'{"id":"steer-pending","result":{"turnId":"current"}}\n', padding=65529)
        self.assertEqual(self.frames[-1], dict(type="steer_ack", id="pending", accepted=True))

    def test_completion_preserves_success_at_eof_with_partial_reply(self):
        self.run_completion(b'{"id":')
        self.assertFalse(any(f["type"] == "steer_ack" for f in self.frames))

    def test_completion_does_not_wait_for_an_open_pipe_or_accept_other_replies(self):
        self.run_completion(b'{"id":"steer-other","result":{"turnId":"current"}}\n', eof=False)
        self.assertFalse(any(f["type"] == "steer_ack" for f in self.frames))

    def test_completion_does_not_acknowledge_a_steer_still_waiting_to_be_written(self):
        (self.work / "steer-0-pending").write_text('{"prompt":"extra","images":[]}')
        self.rpc.turn_id = "current"
        self.rpc.steer()
        with patch.object(codex_rpc.os, "write", side_effect=BlockingIOError):
            self.run_completion(b'{"id":"steer-pending","result":{"turnId":"current"}}\n')
        self.assertTrue(self.rpc.outgoing)
        self.assertFalse(any(f["type"] == "steer_ack" for f in self.frames))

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
        self.request(14)
        self.assertFalse(self.rpc.pending)
        self.assertIsNone(self.t["codexApproval"])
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
