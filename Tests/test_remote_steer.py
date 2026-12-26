"""Exercise the real controller and worker with an offline, streaming Claude stub."""

import json
import os
import signal
import subprocess
import sys
import time
import unittest
import uuid
from unittest.mock import patch

if __package__:
    from . import test_transport_remote as fixtures
else:
    import test_transport_remote as fixtures


CLI = r"""
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
if args == ["auth", "status"]:
    print(json.dumps(dict(loggedIn=True, authMethod="claude.ai",
                          apiProvider="firstParty", subscriptionType="max")))
    sys.exit(0)

def emit(**frame):
    print(json.dumps(frame), flush=True)

def receive():
    frame = json.loads(sys.stdin.buffer.readline())
    with (Path.home() / "calls").open("a") as log:
        print(json.dumps(dict(pid=os.getpid(), frame=frame)), file=log)
    return frame

assert "--replay-user-messages" in args
session = args[args.index("--session-id") + 1]
receive()
emit(type="system", subtype="init", session_id=session)
split = os.environ.get("SPLIT_RESULTS")
ids = []
for index in range(int(os.environ["STEER_COUNT"])):
    frame = receive()
    if not os.environ.get("SKIP_REPLAY") and (not split or index == 0):
        emit(type="user", uuid=frame["uuid"], isReplay=True,
             session_id=session, message=frame["message"])
    if split:
        ids.append(frame["uuid"])
        if index == 0:
            emit(type="result", subtype="success", session_id=session,
                 result="first", queued_turn_count=1, user_message_uuids=ids)
if os.environ.get("EARLY_EXIT") == "queued":
    emit(type="result", subtype="success", session_id=session,
         result="unfinished", queued_turn_count=1)
    sys.exit(0)
emit(type="result", subtype="success", session_id=session, is_error=False,
     result="OK", queued_turn_count=0, user_message_uuids=ids)
# A real interactive CLI waits for the writer to close after its last result.
# An extra submission (including a duplicate) is a failure, not a second turn.
assert sys.stdin.buffer.read() == b""
if os.environ.get("EARLY_EXIT") == "truncated":
    sys.stdout.write('{"type":"result","subtype":"error')
    sys.exit(0)
if split:
    emit(type="result", subtype="success", session_id=session,
         result="flushed", user_message_uuids=ids)
"""


def frame(text):
    return {
        "type": "user",
        "message": {"role": "user", "content": [{"type": "text", "text": text}]},
    }


@unittest.skipUnless(sys.platform == "darwin", "macOS desktop worker")
class RemoteSteeringTests(unittest.TestCase):
    def setUp(self):
        # Use the fixture without inheriting or re-discovering all its tests.
        self.remote = fixtures.WorkerTest()
        self.addCleanup(self.remote.doCleanups)
        self.remote.setUp()
        self.transport = fixtures.t.for_target("offline.invalid")
        self.enterContext(patch.object(self.transport, "_call", self.remote.control))

    def start(self, count):
        r = self.remote
        r.make_job(steer=True)
        (r.home / ".local/bin/claude").write_text("#!" + sys.executable + "\n" + CLI)
        self.process = subprocess.Popen(
            ["/usr/bin/perl", str(fixtures.t._LIB / "worker.pl"), str(r.job)],
            cwd=r.job,
            env=dict(r.env, STEER_COUNT=str(count)),
            start_new_session=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        self.addCleanup(self.stop)
        self.wait_frame("system")

    def stop(self):
        if self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGKILL)
        self.process.communicate(timeout=5)

    def frames(self):
        path = self.remote.job / "stream"
        if not path.exists():
            return []
        return [
            json.loads(line)
            for line in path.read_bytes().splitlines(keepends=True)
            if line.endswith(b"\n")
        ]

    def wait_frame(self, kind):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if any(row["type"] == kind for row in self.frames()):
                return
            if self.process.poll() is not None:
                break
            time.sleep(0.02)
        self.fail(f"Missing live {kind} frame, worker exit {self.process.poll()}")

    def steer(self, mid, text, jid=None):
        return self.transport.steer(jid or self.remote.jid, mid, frame(text))

    def finish(self):
        _, err = self.process.communicate(timeout=8)
        self.assertEqual(self.process.returncode, 0, err)
        self.assertEqual(self.remote.state(), "ok")
        state, _, rows = self.transport.poll(self.remote.jid, 0)
        self.assertEqual(state, "ok")
        return [row for row in rows if row["type"] == "steer_ack"]

    def test_order_and_retry_in_one_live_process(self):
        self.start(3)
        first = uuid.uuid4().hex
        second, third = sorted([uuid.uuid4().hex, uuid.uuid4().hex], reverse=True)
        messages = [
            (first, "补充要求\n第二行"),
            (second, "中" * 40000),
            (third, "最后"),
        ]
        self.assertFalse(self.steer(first, "其他会话", uuid.uuid4().hex))
        self.assertTrue(self.steer(*messages[0]))
        self.assertTrue(self.steer(*messages[0]))
        self.wait_frame("steer_ack")
        for item in messages:  # Repeat the first ID again after its ACK.
            self.assertTrue(self.steer(*item))
        acks = self.finish()
        self.assertEqual([a["id"] for a in acks], [mid for mid, _ in messages])
        self.assertTrue(all(a["accepted"] is True for a in acks))
        calls = self.remote.calls()
        self.assertEqual(len({item["pid"] for item in calls}), 1)
        self.assertEqual(calls[0]["frame"]["message"], self.remote.message["message"])
        self.assertEqual(
            [(c["frame"]["uuid"], c["frame"]["message"]) for c in calls[1:]],
            [(str(uuid.UUID(hex=i)), frame(text)["message"]) for i, text in messages],
        )
        self.assertFalse(self.steer(uuid.uuid4().hex, "迟到"))

    def test_initial_result_shuts_down_without_an_extra_message(self):
        self.start(0)
        self.assertEqual(self.finish(), [])
        self.assertEqual(len(self.remote.calls()), 1)

    def check_incomplete(self, case):
        self.remote.env["EARLY_EXIT"] = case
        self.start(1)
        self.assertTrue(self.steer(uuid.uuid4().hex, "继续修改"))
        _, err = self.process.communicate(timeout=8)
        self.assertNotEqual(self.process.returncode, 0, err)
        self.assertEqual(self.remote.state(), "invalid_response")
        self.assertFalse((self.remote.job / "result").exists())

    def test_clean_exit_with_a_result_still_queued_does_not_publish(self):
        self.check_incomplete("queued")

    def test_truncated_frame_after_success_does_not_publish(self):
        self.check_incomplete("truncated")

    def test_queued_result_keeps_input_open_and_final_ids_ack_only_once(self):
        self.remote.env["SPLIT_RESULTS"] = "1"
        self.start(2)
        first, second = uuid.uuid4().hex, uuid.uuid4().hex
        self.assertTrue(self.steer(first, "有回显"))
        self.wait_frame("result")
        self.assertTrue(self.steer(second, "仅在结果中确认"))
        acks = self.finish()
        self.assertEqual([row["id"] for row in acks], [first, second])
        self.assertTrue(all(row["accepted"] is True for row in acks))
        self.assertEqual(
            [row["result"] for row in self.frames() if row["type"] == "result"],
            ["first", "OK", "flushed"],
        )
        self.assertFalse(any(row.get("isReplay") for row in self.frames()))

    def test_mismatched_id_cannot_claim_the_message(self):
        self.start(1)
        mid = uuid.uuid4().hex
        wrong = (
            json.dumps(dict(frame("不匹配"), uuid=str(uuid.uuid4()))).encode() + b"\n"
        )
        with self.assertRaises(subprocess.CalledProcessError):
            self.remote.control("steer", self.remote.jid, mid, payload=wrong)
        self.assertTrue(self.steer(mid, "匹配"))
        self.assertEqual([a["id"] for a in self.finish()], [mid])
        self.assertEqual(
            self.remote.calls()[1]["frame"]["message"], frame("匹配")["message"]
        )

    def test_write_without_replay_is_not_an_acknowledgement(self):
        self.remote.env["SKIP_REPLAY"] = "1"
        self.start(1)
        self.assertTrue(self.steer(uuid.uuid4().hex, "未回显"))
        self.assertFalse(any(row["accepted"] for row in self.finish()))

    def test_legacy_job_cannot_be_steered(self):
        self.remote.make_job()
        (self.remote.job / "started").mkdir()
        self.assertFalse(self.steer(uuid.uuid4().hex, "旧任务"))
        self.assertFalse((self.remote.home / "calls").exists())
