"""MiniCode's real durable queues and Git merger, with a fully offline mini.

Run with `python3 -m unittest discover -s Tests -p 'test_engine*.py'`.
"""

from __future__ import annotations

import json
import shutil
import sys
import threading
import unittest
import uuid
from collections import defaultdict, deque
from contextlib import contextmanager
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import engine


def uid():
    return uuid.uuid4().hex


def init(sid):
    return {
        "type": "system",
        "subtype": "init",
        "session_id": str(uuid.UUID(hex=sid)),
        "model": "claude-test",
    }


def result(sid, text="已完成"):
    return {
        "type": "result",
        "subtype": "success",
        "session_id": str(uuid.UUID(hex=sid)),
        "is_error": False,
        "result": text,
        "duration_ms": 42,
        "num_turns": 1,
    }


def stream(kind, **fields):
    return {"type": "stream_event", "event": {"type": kind, **fields}}


def bash_frames(command, output):
    tool = {
        "type": "tool_use",
        "name": "Bash",
        "id": "toolu_bash",
        "input": {"command": command},
    }
    reply = {"type": "tool_result", "tool_use_id": tool["id"], "content": output}
    return [
        {"type": "assistant", "message": {"id": "msg_bash", "content": [tool]}},
        {"type": "user", "message": {"role": "user", "content": [reply]}},
    ]


@contextmanager
def block_call(obj, name):
    """Pause an operation between entry and return while foreground events run."""
    started = threading.Event()
    release = threading.Event()
    original = getattr(obj, name)

    def gate(*args, **kwargs):
        started.set()
        if not release.wait(8):
            raise RuntimeError(f"test did not release {name}")
        return original(*args, **kwargs)

    with patch.object(obj, name, side_effect=gate):
        try:
            yield started
        finally:
            release.set()


class FakeMini:
    """Script failures separately from the durable job receipts and SDK output."""

    class Offline(Exception):
        pass

    def __init__(self):
        self.jobs = {}
        self.attempts = []
        self.polls = defaultdict(list)
        self.downloads = []
        self.cancellations = []
        self.cleanups = []
        self.frames = defaultdict(deque)
        self.hold_from = {}
        self.fail_ack = set()
        self.fail_download = defaultdict(deque)
        self.cancel_result = {}
        self.cancelled = set()
        self.cancel_failures = defaultdict(deque)
        self.edits = defaultdict(dict)
        self.upload_started = threading.Event()
        self.stop_upload = threading.Event()
        self.hold_upload = set()

    def dispatch(self, jid, sid, base, message, options):
        self.attempts.append(jid)
        info = {
            "sid": sid,
            "message": deepcopy(message),
            "options": dict(options),
            "files": {
                str(p.relative_to(base)): p.read_bytes()
                for p in base.rglob("*")
                if p.is_file()
            },
        }
        if self.jobs.setdefault(jid, info) != info:
            raise AssertionError("retry changed the job payload")
        if jid in self.hold_upload:
            self.upload_started.set()
            if not self.stop_upload.wait(8):
                raise RuntimeError("test upload was never interrupted")
            return "cancelled"
        if jid in self.fail_ack:
            self.fail_ack.remove(jid)
            raise self.Offline("upload acknowledgment lost")
        return "running"

    def poll(self, jid, offset):
        self.polls[jid].append(offset)
        if jid in self.hold_from and offset >= self.hold_from[jid]:
            return "running", offset, []
        if self.frames[jid]:
            value = self.frames[jid].popleft()
            if isinstance(value, Exception):
                raise value
            return value
        if jid in self.cancelled:
            return "cancelled", offset, []
        sid = self.jobs[jid]["sid"]
        return "ok", offset + 100, [init(sid), result(sid)]

    def download(self, jid, dest):
        self.downloads.append(jid)
        if self.fail_download[jid]:
            raise self.fail_download[jid].popleft()
        dest.mkdir()
        for name, data in (self.jobs[jid]["files"] | self.edits[jid]).items():
            if data is not None:
                p = dest / name
                p.parent.mkdir(exist_ok=True, parents=True)
                p.write_bytes(data)

    def cancel(self, jid):
        self.cancellations.append(jid)
        if self.cancel_failures[jid]:
            raise self.cancel_failures[jid].popleft()
        state = self.cancel_result.get(jid, "cancelled")
        if state == "cancelled":
            self.cancelled.add(jid)
        self.hold_from.pop(jid, None)
        self.stop_upload.set()
        return state

    def cleanup(self, jid):
        self.cleanups.append(jid)

    def doctor(self):
        return {"online": True, "auth": True, "version": "test", "message": "test"}


class LegacyProbeMixin:
    """Replay pre-v1 scenarios whose simulated workers only speak the marker protocol."""
    def bind_sources(self, turn, parent=None):
        super().bind_sources(turn, parent)
        turn.pop("_orchestrationVersion", None)
        turn.pop("_planChannel", None)
        turn["_legacyProtocol"] = True


class Probe(engine.Engine):
    """Wait for observable checkpoints, never for arbitrary wall time."""

    def __init__(self, root, remote):
        self.changed = threading.Condition()
        self.pending = 0
        self.history = []
        super().__init__(root, remote, self.observe)

    def observe(self, event):
        with self.changed:
            # Emulate the actual JSON line boundary and avoid sharing mutable blocks.
            self.history.append(json.loads(json.dumps(event)))
            self.changed.notify_all()

    def background(self, target, *args):
        with self.changed:
            self.pending += 1

        def work():
            try:
                target(*args)
            finally:
                with self.changed:
                    self.pending -= 1
                    self.changed.notify_all()

        super().background(work)

    def pause(self, jid, duration):
        super().pause(jid, min(duration, 0.02))

    def wait(self, predicate):
        with self.changed:
            if not self.changed.wait_for(predicate, timeout=12):
                raise AssertionError(f"checkpoint not reached: {self.history[-4:]}")

    def event(self, jid, phase=None, where=lambda t: True):
        def found():
            return any(
                e["kind"] == "turn"
                and (t := e["turn"])["jid"] == jid
                and (phase is None or t["phase"] == phase)
                and where(t)
                for e in self.history
            )

        self.wait(found)

    def phases(self, jid):
        return [
            e["turn"]["phase"]
            for e in self.history
            if e["kind"] == "turn" and e["turn"]["jid"] == jid
        ]

    def idle(self, allow_problem=False):
        self.wait(lambda: self.pending == 0)
        errors = [x for x in self.history if x["kind"] == "problem"]
        if errors and not allow_problem:
            raise AssertionError(f"unexpected background errors: {errors}")

    def stop(self):
        self.shutdown()
        self.transport.stop_upload.set()
        self.idle(allow_problem=True)


class EngineTest(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(prefix="MiniCode 离线队列 ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.store = self.root / "本机记录"
        self.project = self.root / "项目"
        self.project.mkdir()
        (self.project / "one.txt").write_text("original\n")
        self.mini = FakeMini()
        self.sid = uid()
        self.client = self.start()

    def start(self):
        client = Probe(self.store, self.mini)
        self.addCleanup(client.stop)
        return client

    def restart(self):
        self.client.stop()
        self.client = self.start()
        self.client.restore()

    def make(self, **kwargs):
        return {
            "op": "send",
            "project": str(self.project),
            "jid": uid(),
            "sid": self.sid,
            "mode": "ask",
            "prompt": "请检查项目",
            **kwargs,
        }

    def send(self, message):
        self.client.command(message)
        return message["jid"]

    def command(self, name, jid, **kwargs):
        self.client.command(dict(op=name, jid=jid, **kwargs))

    def finished(self, jid, phase="done"):
        self.client.idle()
        turn = self.client.turns[jid]
        self.assertEqual(turn["phase"], phase, turn.get("error"))
        self.assertGreaterEqual(turn["ended"], turn["started"])
        return turn

    def record(self, jid):
        return self.store / "Runs" / jid / "turn.json"

    def test_waiting_lead_rechecks_review_after_author_clarifies(self):
        group = uid()
        author = self.make(groupID=group, teamFlow="review", teamInputs=[], phase="done")
        reviewer = self.make(
            sid=uid(), groupID=group, teamFlow="review", teamInputs=[author["jid"]],
            phase="run", _teamBrief="复核初稿",
        )
        lead = self.make(
            sid=uid(), groupID=group, teamFlow="review", phase="waiting",
            teamInputs=[author["jid"], reviewer["jid"]],
        )
        self.client.turns.update({row["jid"]: row for row in (author, reviewer, lead)})

        def finish_during_wait(settled):
            self.assertFalse(settled())
            reply = dict(author, jid=uid(), questionSource=author["jid"])
            author["responseJID"] = reply["jid"]
            self.client.turns[reply["jid"]] = reply
            reviewer["phase"] = "done"
            self.assertTrue(settled())
            return True

        with patch.object(self.client.team_changed, "wait_for", side_effect=finish_during_wait):
            with self.assertRaisesRegex(ValueError, "接力顺序不匹配"):
                self.client.prepare_team(lead)
        self.assertNotIn("_teamBrief", lead)
        self.assertEqual(reviewer["teamInputs"], [author["jid"]])

    def test_receive_reuses_the_job_transport_after_default_target_changes(self):
        t = engine.new_turn(self.make(mode="edit"), self.store)
        t.update(_step="receive", phase="receive", _attempted=True, _claudeTarget="old")
        job = self.record(t["jid"]).parent
        job.mkdir()
        receivers = []

        def connect(target):
            self.assertEqual(target, "old")
            remote = FakeMini()

            def receive(jid, dest):
                self.assertEqual(jid, t["jid"])
                receivers.append(remote)
                if len(receivers) == 1:
                    raise remote.Offline("传输中断")
                (job / "stop").touch()

            remote.download = receive
            return remote

        self.mini.for_target = connect
        with patch.object(self.client, "discard_transient"):
            self.client._run(t, None)
        self.assertEqual(t["phase"], "cancelled")
        self.assertEqual(len(receivers), 2)
        self.assertIs(receivers[0], receivers[1])

    def test_idle_poll_backoff_resets_after_init_without_restarting_the_job(self):
        msg = self.make()
        jid = msg["jid"]
        self.mini.frames[jid].extend(
            [("running", 0, [])] * 5
            + [("running", 37, [init(self.sid)]), ("running", 37, [])]
            + [("running", 91, [result(self.sid)]), ("ok", 91, [])]
        )
        waits = []
        with patch.object(self.client, "pause", lambda target, delay: waits.append((target, delay))):
            self.send(msg)
            turn = self.finished(jid)
        self.assertEqual(self.mini.attempts, [jid])
        self.assertEqual(self.mini.polls[jid], [0] * 6 + [37, 37, 91])
        self.assertEqual([key for key, _ in waits], [jid] * 8)
        delays = [duration for _, duration in waits]
        self.assertEqual(delays[:5], sorted(delays[:5]))
        self.assertEqual(delays[3:5], [0.67, 0.67])
        self.assertLess(max(delays[5:7]), 0.22)
        self.assertEqual(delays[-1], 0.22)
        self.assertEqual([b["body"] for b in turn["blocks"]], ["已完成"])

    def test_retry_upload_ack_and_poll_from_saved_offset_without_double_send(self):
        msg = self.make(model="opus[1m]", effort="high")
        jid = msg["jid"]
        self.mini.fail_ack.add(jid)
        self.mini.frames[jid].extend(
            [
                ("running", 170, [init(self.sid)]),
                self.mini.Offline("poll failed"),
                ("running", 587, [result(self.sid)]),
                # Real CLI can emit result before the final process transition.
                ("ok", 587, []),
            ]
        )
        self.send(msg)
        self.send(msg)
        t = self.finished(jid)
        self.assertEqual(self.mini.attempts, [jid, jid])
        self.assertEqual(list(self.mini.jobs), [jid])
        self.assertEqual(self.mini.polls[jid], [0, 170, 170, 587])
        self.assertEqual(self.client.phases(jid).count("offline"), 2)
        self.assertEqual(t["error"], "")
        self.assertEqual(t["_offset"], 587)
        self.assertEqual([b["body"] for b in t["blocks"]], ["已完成"])
        self.assertEqual(self.mini.downloads, [])
        self.assertEqual(self.mini.cleanups, [jid])
        self.assertEqual(
            {k: v for k,v in self.mini.jobs[jid]["options"].items() if k != "request"},
            {"model": "opus[1m]", "mode": "ask", "effort": "high", "resume": False},
        )
        self.send(msg)
        self.restart()
        self.send(msg)
        self.finished(jid)
        self.assertEqual(self.mini.attempts, [jid, jid])
        for event in self.client.history:
            if event["kind"] == "turn":
                self.assertFalse(any(key.startswith("_") for key in event["turn"]))

    def test_restore_mid_stream_with_queued_turn_and_native_session(self):
        msg, second = self.make(), self.make()
        jid = msg["jid"]
        self.mini.hold_from[jid] = 409
        self.mini.frames[jid].extend(
            [
                (
                    "running",
                    409,
                    [
                        init(self.sid),
                        stream("message_start", message={"id": "m-a"}),
                        stream(
                            "content_block_delta",
                            index=1,
                            delta={"type": "text_delta", "text": "第一"},
                        ),
                    ],
                ),
                (
                    "ok",
                    850,
                    [
                        stream(
                            "content_block_delta",
                            index=1,
                            delta={"type": "text_delta", "text": "段"},
                        ),
                        result(self.sid, "第一段"),
                    ],
                ),
            ]
        )
        self.send(msg)
        queued = self.send(second)
        self.client.event(jid, "run", where=lambda t: bool(t["blocks"]))
        self.client.stop()
        self.assertEqual(json.loads(self.record(jid).read_text())["_offset"], 409)
        self.assertEqual(json.loads(self.record(queued).read_text())["phase"], "queued")
        self.assertNotIn(jid, self.mini.cleanups)
        self.mini.hold_from.pop(jid)
        self.restart()
        self.finished(queued)
        t = self.finished(jid)
        self.assertEqual([b["body"] for b in t["blocks"]], ["第一段"])
        self.assertEqual(self.mini.attempts, [jid, queued])
        self.assertEqual(self.mini.polls[jid].count(0), 1)
        self.assertEqual(self.mini.polls[jid][-1], 409)
        self.assertTrue(self.mini.jobs[queued]["options"]["resume"])
        self.assertEqual(t["native"], str(uuid.UUID(hex=self.sid)))

    def test_tool_output_survives_recovery_and_edit_snapshot_cleanup(self):
        msg = self.make(mode="edit")
        jid = msg["jid"]
        command = "echo 测试\n" * 200
        raw = "日志\n" * 3000 + "full-output-tail\n"
        events = bash_frames(command, raw)
        self.mini.edits[jid]["one.txt"] = b"completed\n"
        self.mini.hold_from[jid] = 1200
        self.mini.frames[jid].extend(
            [
                ("running", 1200, [init(self.sid), *events]),
                self.mini.Offline("lost after tool"),
                ("ok", 1600, [*events, result(self.sid)]),
            ]
        )
        self.send(msg)
        self.client.event(jid, "run", where=lambda t: bool(t["blocks"]))
        self.client.stop()
        record = self.record(jid)
        tool = json.loads(record.read_text())["blocks"][0]
        self.assertEqual(tool["body"], command)
        self.assertRegex(tool["outputID"], r"^[0-9a-f]{32}$")
        folder = record.parent / "ToolOutput"
        saved = folder / (tool["outputID"] + ".txt")
        self.assertEqual(saved.read_bytes(), raw.encode("utf-8"))
        self.assertLess(len(tool["detail"]), 4200)
        self.assertNotIn("full-output-tail", record.read_text())
        self.assertNotIn("full-output-tail", json.dumps(self.client.history))
        self.mini.hold_from.pop(jid)
        self.restart()
        done = self.finished(jid)
        self.assertIn("offline", self.client.phases(jid))
        self.assertEqual(done["blocks"][0], tool)
        self.assertEqual(len(done["blocks"]), 2)
        self.assertFalse((record.parent / "base").exists())
        self.assertEqual(list(folder.iterdir()), [saved])
        self.assertNotIn("full-output-tail", json.dumps(self.client.history))
        self.restart()
        self.assertEqual(self.finished(jid)["blocks"][0], tool)
        self.client.event(jid, "done", where=lambda t: t["blocks"][0] == tool)
        self.assertEqual(saved.read_bytes(), raw.encode("utf-8"))
        self.assertEqual(self.mini.attempts, [jid])
        self.assertEqual(self.mini.polls[jid].count(0), 1)

    def test_unwritable_output_directory_does_not_interrupt_job(self):
        msg = self.make()
        jid = msg["jid"]
        stage = self.record(jid).parent
        stage.mkdir()
        (stage / "ToolOutput").write_text("occupied")
        events = bash_frames("ls", "x" * 5000 + "missing-tail")
        self.mini.frames[jid].append(
            ("ok", 500, [init(self.sid), *events, result(self.sid)])
        )
        self.send(msg)
        turn = self.finished(jid)
        tool, reply = turn["blocks"]
        self.assertNotIn("outputID", tool)
        self.assertEqual(tool["state"], "ok")
        self.assertIn("未保存", tool["detail"])
        self.assertNotIn("missing-tail", self.record(jid).read_text())
        self.assertEqual(reply["body"], "已完成")
        self.assertEqual((stage / "ToolOutput").read_text(), "occupied")
        self.assertEqual(self.mini.cleanups, [jid])

    def test_serial_inside_one_session_parallel_across_sessions(self):
        first = self.make(mode="edit")
        jid = first["jid"]
        self.mini.hold_from[jid] = 0
        self.mini.edits[jid]["one.txt"] = b"written by first\n"
        self.send(first)
        self.client.event(jid, "run")
        queued = self.send(self.make())
        other = self.send(self.make(sid=uid()))
        self.client.event(other, "done")
        self.assertNotIn(queued, self.mini.jobs)
        self.assertEqual(self.client.phases(queued), ["queued"])
        self.assertFalse(self.mini.jobs[other]["options"]["resume"])
        del self.mini.hold_from[jid]
        self.client.command({"op": "reconnect"})
        self.finished(queued)
        self.assertEqual(self.mini.attempts, [jid, other, queued])
        self.assertTrue(self.mini.jobs[queued]["options"]["resume"])
        self.assertEqual(
            self.mini.jobs[queued]["files"]["one.txt"], b"written by first\n"
        )
        self.assertEqual(self.mini.jobs[other]["files"]["one.txt"], b"original\n")
        self.assertEqual(self.finished(jid)["merge"], "applied")
        self.assertTrue(any(e["kind"] == "device" for e in self.client.history))

    def test_cancel_active_and_queued_turns_keeps_next_available(self):
        msg = self.make()
        jid = msg["jid"]
        self.mini.hold_from[jid] = 0
        self.send(msg)
        self.client.event(jid, "run")
        queued = self.send(self.make())
        following = self.send(self.make())
        self.command("cancel", queued)
        self.command("cancel", jid)
        self.finished(following)
        self.finished(jid, "cancelled")
        self.finished(queued, "cancelled")
        self.assertEqual(self.mini.cancellations, [jid])
        self.assertEqual(self.mini.attempts, [jid, following])
        self.assertFalse(self.mini.jobs[following]["options"]["resume"])
        self.assertNotIn(queued, self.mini.cleanups)
        self.command("cancel", jid)
        self.assertEqual(self.mini.cancellations, [jid])
        self.restart()
        self.finished(queued, "cancelled")
        self.assertEqual(self.mini.attempts, [jid, following])

    def test_cancel_during_blocked_upload_does_not_start_followup(self):
        msg = self.make(mode="edit")
        jid = msg["jid"]
        self.mini.hold_upload.add(jid)
        self.send(msg)
        self.assertTrue(self.mini.upload_started.wait(5))
        self.command("cancel", jid)
        self.finished(jid, "cancelled")
        self.assertEqual(set(self.mini.cancellations), {jid})
        self.assertEqual(self.mini.attempts, [jid])
        self.assertEqual(self.mini.downloads, [])
        self.assertLessEqual(len(self.mini.polls[jid]), 1)

    def test_cancel_after_init_but_before_first_answer_resumes_on_next_prompt(self):
        msg = self.make()
        jid = msg["jid"]
        self.mini.frames[jid].append(("running", 210, [init(self.sid)]))
        self.mini.hold_from[jid] = 210
        self.send(msg)
        self.client.event(jid, "run", where=lambda t: bool(t["native"]))
        self.mini.cancel_failures[jid].append(
            self.mini.Offline("offline while stopping")
        )
        self.command("cancel", jid)
        self.finished(jid, "cancelled")
        self.assertIn("offline", self.client.phases(jid))
        self.assertEqual(self.mini.cancellations, [jid, jid])
        self.restart()
        second = self.send(self.make())
        self.finished(second)
        self.assertTrue(self.mini.jobs[second]["options"]["resume"])

    def test_cancel_drains_init_that_arrived_between_ui_poll_and_remote_stop(self):
        msg = self.make()
        jid = msg["jid"]
        self.mini.hold_from[jid] = 0
        self.send(msg)
        self.client.event(jid, "run")
        # The mini wrote init since the last client poll. Its session now
        # exists even though no assistant output had time to reach the UI.
        self.mini.frames[jid].append(("cancelled", 210, [init(self.sid)]))
        self.command("cancel", jid)
        stopped = self.finished(jid, "cancelled")
        self.assertEqual(stopped["native"], str(uuid.UUID(hex=self.sid)))
        second = self.send(self.make())
        self.finished(second)
        self.assertTrue(self.mini.jobs[second]["options"]["resume"])

    def test_stop_drains_failed_stream_across_disconnect_before_cleanup(self):
        for state in ("network_error", "interrupted"):
            with self.subTest(state=state):
                sid = uid()
                msg = self.make(sid=sid)
                jid = msg["jid"]
                self.mini.hold_from[jid] = 0
                self.mini.cancel_result[jid] = state
                self.send(msg)
                self.client.event(jid, "run")
                delta = stream("content_block_delta", index=0, delta=dict(type="text_delta", text="尾部正文"))
                failed = dict(type="result", subtype="error", result="合成故障", usage=dict(output_tokens=37))
                self.mini.frames[jid].extend([
                    ("running", 81, [init(sid)]),
                    self.mini.Offline("排空期间断线"),
                    ("running", 129, [delta]),
                    (state, 212, [failed]),
                ])
                self.command("cancel", jid)
                self.finished(jid, "cancelled")
                saved = json.loads(self.record(jid).read_text())
                self.assertEqual(self.mini.polls[jid][-4:], [0, 81, 81, 129])
                self.assertEqual(self.mini.cancellations.count(jid), 1)
                self.assertEqual(self.mini.attempts.count(jid), 1)
                self.assertEqual(self.mini.cleanups.count(jid), 1)
                self.assertEqual(saved["_offset"], 212)
                self.assertEqual(saved["native"], str(uuid.UUID(hex=sid)))
                self.assertEqual(saved["outputTokens"], 37)
                self.assertEqual([item["body"] for item in saved["blocks"]], ["尾部正文"])

    def test_stop_does_not_poll_a_missing_or_unstarted_job(self):
        for state in ("missing", "prepared"):
            with self.subTest(state=state):
                t = engine.new_turn(self.make(sid=uid()), self.store)
                jid = t["jid"]
                self.mini.cancel_result[jid] = state
                t.update(_step="upload", phase="upload", _attempted=True)
                self.record(jid).parent.mkdir()
                (self.record(jid).parent / "stop").touch()
                self.client._run(t, None)
                self.client.idle()
                self.assertEqual(json.loads(self.record(jid).read_text())["phase"], "cancelled")
                self.assertEqual(self.mini.polls[jid], [])
                self.assertNotIn(jid, self.mini.attempts)

    def test_remote_completion_beats_cancellation(self):
        msg = self.make()
        jid = msg["jid"]
        self.mini.hold_from[jid] = 0
        self.mini.cancel_result[jid] = "ok"
        self.send(msg)
        self.client.event(jid, "run")
        self.command("cancel", jid)
        self.assertEqual(self.finished(jid)["blocks"][0]["body"], "已完成")
        self.assertEqual(self.mini.cancellations, [jid])
        self.assertEqual(self.mini.attempts, [jid])

    def test_stop_wins_before_local_write_even_if_remote_edit_finished(self):
        msg = self.make(mode="edit")
        jid = msg["jid"]
        self.mini.hold_from[jid] = 0
        self.mini.cancel_result[jid] = "ok"
        self.mini.edits[jid]["one.txt"] = b"must not write\n"
        self.send(msg)
        self.client.event(jid, "run")
        self.command("cancel", jid)
        row = self.finished(jid, "cancelled")
        self.assertEqual(row["native"], str(uuid.UUID(hex=self.sid)))
        self.assertEqual(row["written"], [])
        self.assertEqual(self.mini.downloads, [])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")

    def test_offline_while_receiving_can_stop_without_waiting_for_remote(self):
        msg = self.make(mode="agent")
        jid = msg["jid"]
        self.mini.edits[jid]["one.txt"] = b"must not write\n"
        with patch.object(
            self.mini, "download", side_effect=self.mini.Offline("receiving offline")
        ):
            self.send(msg)
            self.client.event(jid, "offline", lambda t: t["canStop"])
            self.command("cancel", jid)
            self.finished(jid, "cancelled")
        self.restart()
        self.finished(jid, "cancelled")
        self.assertEqual(self.mini.attempts, [jid])
        self.assertEqual(self.mini.cancellations, [])
        self.assertEqual(self.mini.downloads, [])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")

    def test_stop_marker_on_disk_prevents_receive_and_auto_merge_after_restart(self):
        msg = self.make(mode="edit")
        jid = msg["jid"]
        self.mini.edits[jid]["one.txt"] = b"must not write\n"
        with patch.object(
            self.mini, "download", side_effect=self.mini.Offline("offline")
        ):
            self.send(msg)
            self.client.event(jid, "offline")
            self.client.stop()
        # The foreground wrote the durable stop before the worker got to see it.
        (self.record(jid).parent / "stop").touch()
        self.restart()
        self.finished(jid, "cancelled")
        self.assertNotIn("merge", self.client.phases(jid))
        self.assertEqual(self.mini.downloads, [])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")

    def test_stop_while_download_or_summary_in_flight_cannot_race_local_write(self):
        for obj, name in [(self.mini, "download"), (engine.changes, "summary")]:
            with self.subTest(blocked=name):
                msg = self.make(mode="agent", sid=uid())
                jid = msg["jid"]
                self.mini.edits[jid]["one.txt"] = b"must not write\n"
                with block_call(obj, name) as busy:
                    self.send(msg)
                    self.assertTrue(busy.wait(5))
                    self.client.event(jid, "receive", lambda t: t["canStop"])
                    self.command("cancel", jid)
                    self.client.event(jid, "stopping", lambda t: not t["canStop"])
                row = self.finished(jid, "cancelled")
                self.assertEqual(row["written"], [])
                self.assertNotIn("merge", self.client.phases(jid))
                self.assertEqual(self.mini.cancellations, [])
                self.assertEqual((self.project / "one.txt").read_text(), "original\n")

    def test_merge_is_a_non_interruptible_local_transaction(self):
        msg = self.make(mode="edit")
        jid = msg["jid"]
        self.mini.edits[jid]["one.txt"] = b"committed\n"
        with block_call(engine.workflow, "apply_changes") as busy:
            self.send(msg)
            self.assertTrue(busy.wait(5))
            self.client.event(jid, "merge", lambda t: not t["canStop"])
            self.command("cancel", jid)
            self.assertFalse((self.record(jid).parent / "stop").exists())
        self.assertEqual(self.finished(jid)["merge"], "applied")
        self.assertEqual((self.project / "one.txt").read_text(), "committed\n")
        self.assertEqual(self.mini.cancellations, [])
        for e in self.client.history:
            if e["kind"] == "turn":
                t = e["turn"]
                self.assertEqual(t["canStop"], t["phase"] not in {"merge", "done"})

    def recover_at_tail(self):
        msg = self.make(mode="edit")
        older = msg["jid"]
        self.mini.fail_download[older].append(RuntimeError("volume unavailable"))
        self.mini.edits[older]["one.txt"] = b"recovered\n"
        self.send(msg)
        self.assertTrue(self.finished(older, "error")["recoverable"])
        current = self.make()
        running = current["jid"]
        self.mini.hold_from[running] = 0
        self.send(current)
        self.client.event(running, "run")
        waiting = self.send(self.make())
        self.command("recover", older)
        self.assertEqual(self.client.phases(older)[-1], "queued")
        self.assertEqual(self.client.phases(running)[-1], "run")
        self.client.event(
            older, "queued", lambda t: t["canStop"] and not t["recoverable"]
        )
        self.assertEqual(self.mini.downloads, [older])
        return older, running, waiting

    def test_recovered_turn_retains_queue_position_across_restart(self):
        older, running, waiting = self.recover_at_tail()
        self.restart()
        self.assertEqual(
            [t["jid"] for t in self.client.queues[self.sid]], [running, waiting, older]
        )
        self.assertEqual(self.client.phases(older), ["queued"])
        self.assertEqual(self.client.phases(running)[-1], "run")
        del self.mini.hold_from[running]
        self.assertEqual(self.finished(older)["merge"], "applied")
        self.assertEqual(self.mini.attempts, [older, running, waiting])
        self.assertEqual(self.mini.downloads, [older, older])
        events = [
            (e["turn"]["jid"], e["turn"]["phase"])
            for e in self.client.history
            if e["kind"] == "turn"
        ]
        self.assertLess(
            events.index((waiting, "done")), events.index((older, "receive"))
        )
        self.assertEqual((self.project / "one.txt").read_text(), "recovered\n")

    def test_cancel_queued_recovery_does_not_stop_current_or_remove_next(self):
        older, running, waiting = self.recover_at_tail()
        self.command("cancel", older)
        self.client.event(older, "cancelled", lambda t: not t["canStop"])
        self.assertEqual(self.client.phases(running)[-1], "run")
        self.assertEqual(self.client.phases(waiting), ["queued"])
        del self.mini.hold_from[running]
        self.finished(older, "cancelled")
        self.finished(running)
        self.finished(waiting)
        self.assertEqual(self.mini.attempts, [older, running, waiting])
        self.assertEqual(self.mini.cancellations, [])
        self.assertEqual(self.mini.downloads, [older])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")

    def test_bootstrap_failure_does_not_poison_next_session_request(self):
        msg = self.make()
        jid = msg["jid"]
        self.mini.frames[jid].append(("no_login", 0, []))
        self.send(msg)
        other = self.send(self.make())
        first = self.finished(jid, "error")
        self.assertIn("登录", first["error"])
        self.assertFalse(first["recoverable"])
        self.finished(other)
        self.assertFalse(self.mini.jobs[other]["options"]["resume"])

    def test_empty_terminal_or_missing_job_never_fabricates_success(self):
        for status, explanation in (
            ("ok", "结果"),
            ("missing", "原任务"),
            ("interrupted", "中断"),
        ):
            with self.subTest(status=status):
                msg = self.make(mode="edit", sid=uid())
                jid = msg["jid"]
                self.mini.frames[jid].append((status, 0, []))
                self.send(msg)
                t = self.finished(jid, "error")
                self.assertIn(explanation, t["error"])
                self.assertFalse(t["recoverable"])
                self.assertEqual(self.mini.attempts.count(jid), 1)
        self.assertFalse(self.mini.downloads)

    def test_receive_error_recovery_after_restart_does_not_invoke_claude_again(self):
        msg = self.make(mode="agent")
        jid = msg["jid"]
        self.mini.edits[jid]["one.txt"] = b"received\n"
        self.mini.fail_download[jid].extend(
            [self.mini.Offline("disconnected"), RuntimeError("disk full")]
        )
        self.send(msg)
        error = self.finished(jid, "error")
        self.assertTrue(error["recoverable"])
        self.assertIn("disk full", error["error"])
        self.assertIn("offline", self.client.phases(jid))
        self.assertFalse(self.mini.cleanups)
        self.assertEqual((self.project / "one.txt").read_bytes(), b"original\n")
        self.restart()
        self.command("recover", jid)
        restored = self.finished(jid)
        self.assertFalse(restored["recoverable"])
        self.assertEqual(restored["merge"], "applied")
        self.assertEqual(self.mini.attempts, [jid])
        self.assertEqual(self.mini.downloads, [jid] * 3)
        self.assertEqual(self.mini.cleanups, [jid])
        self.assertEqual((self.project / "one.txt").read_bytes(), b"received\n")

    def test_local_failure_before_dispatch_does_not_block_same_session(self):
        msg = self.make()
        with patch.object(
            engine.changes, "capture", side_effect=RuntimeError("snapshot busy")
        ):
            jid = self.send(msg)
            self.assertEqual(self.finished(jid, "error")["error"], "snapshot busy")
        next_job = self.send(self.make())
        self.finished(next_job)
        self.assertEqual(self.mini.attempts, [next_job])
        self.assertFalse(self.mini.jobs[next_job]["options"]["resume"])

    def test_deleted_running_stage_does_not_strand_or_replay_queued_turns(self):
        with block_call(self.mini, "poll") as polling:
            first = self.send(self.make())
            self.assertTrue(polling.wait(5))
            second = self.send(self.make())
            third = self.send(self.make())
            shutil.rmtree(self.record(first).parent)

        self.client.idle(allow_problem=True)
        self.assertNotIn(self.sid, self.client.active)
        self.assertFalse(self.client.queues[self.sid])
        self.assertEqual(self.client.phases(first)[-1], "error")
        self.assertFalse(self.record(first).parent.exists())
        self.assertEqual(
            [e.get("jid") for e in self.client.history if e["kind"] == "problem"],
            [first],
        )
        self.assertEqual(self.mini.attempts, [first, second, third])
        self.restart()
        self.finished(second)
        self.finished(third)
        self.assertEqual(self.mini.attempts, [first, second, third])

    def test_bad_record_is_quarantined_without_losing_good_history(self):
        jid = self.send(self.make())
        self.finished(jid)
        bad = self.record(uid())
        bad.parent.mkdir()
        bad.write_text(json.dumps({"sid": self.sid, "jid": bad.parent.name}))
        truncated = self.record(uid())
        truncated.parent.mkdir()
        truncated.write_text("{")
        invalid = self.record(uid())
        invalid.parent.mkdir()
        data = json.loads(self.record(jid).read_text())
        invalid.write_text(
            json.dumps({**data, "jid": invalid.parent.name, "phase": []})
        )
        self.restart()
        self.client.idle(allow_problem=True)
        kinds = [e["kind"] for e in self.client.history]
        self.assertEqual(kinds.count("problem"), 3)
        self.assertEqual(kinds.count("ready"), 1)
        self.assertEqual(set(self.client.turns), {jid})
        self.assertTrue(bad.exists())
        self.assertEqual(truncated.read_text(), "{")
        self.assertEqual(self.mini.attempts, [jid])

    def test_invalid_attachment_never_dispatches_or_leaves_a_project_copy(self):
        missing = self.root / "missing image.png"
        attachment = {
            "path": str(missing),
            "name": missing.name,
            "id": uid(),
            "kind": "image",
        }
        jid = self.send(self.make(prompt="", attachments=[attachment]))
        failed = self.finished(jid, "error")
        self.assertFalse(failed["recoverable"])
        self.assertFalse(self.mini.attempts)
        self.assertFalse((self.record(jid).parent / "base").exists())
        self.assertTrue(self.record(jid).is_file())

    def test_no_changes_and_auto_merge_failure_do_not_replay_model(self):
        first = self.send(self.make(mode="agent"))
        self.assertEqual(self.finished(first)["merge"], "none")
        self.assertFalse((self.record(first).parent / "base").exists())
        self.assertFalse((self.record(first).parent / "result").exists())
        msg = self.make(mode="agent")
        jid = msg["jid"]
        self.mini.edits[jid]["one.txt"] = b"new state\n"
        with patch.object(
            engine.workflow, "apply_changes", side_effect=RuntimeError("locked")
        ):
            self.send(msg)
            t = self.finished(jid)
            self.assertEqual(t["mergeError"], "locked")
            self.assertEqual(t["merge"], "preview")
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")
        self.restart()
        self.command("apply", jid)
        committed = self.finished(jid)
        self.assertEqual((committed["merge"], committed["mergeError"]), ("applied", ""))
        self.assertEqual((self.project / "one.txt").read_text(), "new state\n")
        self.assertEqual(self.mini.attempts, [first, jid])

    def test_final_checkpoint_failure_releases_local_action_and_replays_without_model(
        self,
    ):
        msg = self.make(mode="edit", auto=False)
        jid = msg["jid"]
        self.mini.edits[jid]["one.txt"] = b"applied once\n"
        self.send(msg)
        self.finished(jid)
        original = self.client.save

        def fail_final(t, announce=True):
            if announce and "_localCommand" not in t:
                raise OSError("disk full")
            original(t, announce)

        with patch.object(self.client, "save", side_effect=fail_final):
            self.command("apply", jid)
            self.client.idle(allow_problem=True)
        self.assertNotIn(jid, self.client.local)
        self.assertEqual(
            self.client.history[-1], {"kind": "local", "jid": jid, "action": ""}
        )
        self.assertTrue(
            any(e["kind"] == "problem" and e["jid"] == jid for e in self.client.history)
        )
        self.assertEqual((self.project / "one.txt").read_bytes(), b"applied once\n")
        self.restart()
        self.assertEqual(self.finished(jid)["merge"], "applied")
        self.command("undo", jid)
        self.assertEqual(self.finished(jid)["merge"], "reverted")
        self.assertEqual((self.project / "one.txt").read_bytes(), b"original\n")
        self.assertEqual(self.mini.attempts, [jid])

    def test_manual_merge_diff_restart_undo_and_redo(self):
        msg = self.make(mode="edit", auto=False)
        jid = msg["jid"]
        self.mini.edits[jid] = {"one.txt": b"changed\n", "src/add.txt": b"second\n"}
        self.send(msg)
        t = self.finished(jid)
        self.assertEqual(t["merge"], "preview")
        self.assertEqual(t["written"], [])
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")
        self.assertFalse((self.project / "src/add.txt").exists())
        self.restart()
        self.command("diff", jid, path="one.txt")
        self.client.idle()
        diff = next(e["text"] for e in self.client.history if e["kind"] == "diff")
        self.assertIn("-original", diff)
        self.assertIn("+changed", diff)
        self.command("apply", jid)
        self.assertEqual(self.finished(jid)["written"], ["one.txt", "src/add.txt"])
        self.assertEqual((self.project / "src/add.txt").read_bytes(), b"second\n")
        self.command("apply", jid)
        self.assertEqual(self.finished(jid)["merge"], "applied")
        side = self.project / "local.txt"
        side.write_text("user edit")
        self.restart()
        self.command("undo", jid)
        self.assertEqual(self.finished(jid)["merge"], "reverted")
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")
        self.assertFalse((self.project / "src/add.txt").exists())
        self.command("apply", jid)
        self.assertEqual(self.finished(jid)["merge"], "applied")
        self.assertEqual((self.project / "one.txt").read_bytes(), b"changed\n")
        self.assertEqual(side.read_text(), "user edit")
        self.assertEqual(self.mini.attempts, [jid])

    def test_partial_conflict_contributes_only_clean_paths_then_merges_remainder(self):
        msg = self.make(mode="edit")
        jid = msg["jid"]
        self.mini.hold_from[jid] = 0
        self.mini.edits[jid] = {"one.txt": b"remote\n", "two.txt": b"clean\n"}
        self.send(msg)
        self.client.event(jid, "run")
        first, clean = self.project / "one.txt", self.project / "two.txt"
        first.write_text("new local edit\n")
        del self.mini.hold_from[jid]
        partial = self.finished(jid)
        self.assertEqual(partial["merge"], "partial")
        self.assertEqual(partial["written"], ["two.txt"])
        self.assertEqual(partial["conflicts"], ["one.txt"])
        self.assertEqual(first.read_text(), "new local edit\n")
        self.assertEqual(clean.read_text(), "clean\n")

        first.write_text("original\n")
        self.restart()
        self.command("apply", jid)
        applied = self.finished(jid)
        self.assertEqual(applied["merge"], "applied")
        self.assertEqual(applied["conflicts"], [])
        self.assertEqual(applied["written"], ["one.txt", "two.txt"])
        self.assertEqual(first.read_text(), "remote\n")

        first.write_text("keep later change\n")
        self.command("undo", jid)
        blocked = self.finished(jid)
        self.assertEqual(blocked["merge"], "undoConflict")
        self.assertEqual(blocked["conflicts"], ["one.txt"])
        self.assertEqual(blocked["written"], ["one.txt"])
        self.assertEqual(first.read_text(), "keep later change\n")
        self.assertFalse(clean.exists())

        first.write_text("remote\n")
        self.command("undo", jid)
        reverted = self.finished(jid)
        self.assertEqual(
            (reverted["merge"], reverted["conflicts"], reverted["written"]),
            ("reverted", [], []),
        )
        self.assertEqual(first.read_text(), "original\n")
        self.command("apply", jid)
        redone = self.finished(jid)
        self.assertEqual(redone["merge"], "applied")
        self.assertEqual(redone["written"], ["one.txt", "two.txt"])
        self.assertEqual(first.read_text(), "remote\n")
        self.assertEqual(clean.read_text(), "clean\n")
        self.assertEqual(self.mini.attempts, [jid])

    def test_restore_inflight_local_apply_journal_without_another_dispatch(self):
        msg = self.make(mode="agent", auto=False)
        jid = msg["jid"]
        self.mini.edits[jid] = {"one.txt": None}
        self.send(msg)
        t = self.finished(jid)
        self.assertEqual(t["merge"], "preview")
        checkpoint = self.record(jid)
        before = json.loads(checkpoint.read_text())
        self.command("apply", jid)
        self.assertEqual(self.finished(jid)["merge"], "applied")
        self.assertFalse((self.project / "one.txt").exists())
        # Simulate a crash after the batch journal committed but before the
        # final turn checkpoint. Replaying must not duplicate the edit.
        engine.atomic_json(checkpoint, {**before, "_localCommand": "apply"})
        self.restart()
        self.assertEqual(self.finished(jid)["merge"], "applied")
        self.command("undo", jid)
        self.assertEqual(self.finished(jid)["merge"], "reverted")
        self.assertEqual((self.project / "one.txt").read_text(), "original\n")
        self.assertEqual(self.mini.attempts, [jid])

    def test_codex_speed_is_an_optional_strict_boolean_for_codex_only(self):
        msg = self.make(provider="codex")
        self.assertNotIn("codexFast", engine.new_turn(msg, self.store))
        for fast in (True, False):
            turn = engine.new_turn(dict(msg, codexFast=fast), self.store)
            self.assertIs(turn["codexFast"], fast)
        for bad in (0, 1, "false", None, [], {}):
            with self.subTest(bad=bad), self.assertRaisesRegex(ValueError, "快速模式"):
                engine.new_turn(dict(msg, codexFast=bad), self.store)
        for key in ("members", "agentPresets"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "快速模式"):
                engine.new_turn(msg | {key: [dict(provider="codex", codexFast="true")]}, self.store)
        other = dict(provider="agy", codexFast=True)
        turn = engine.new_turn(self.make(**other, members=[other], agentPresets=[other]), self.store)
        for scope in (turn, turn["_members"][0], turn["_presets"][0]):
            self.assertNotIn("codexFast", scope)

    def test_validate_project_mode_id_and_single_project_session(self):
        for changes in (
            {"jid": "../bad"},
            {"sid": 23},
            {"project": str(self.store)},
            {"project": str(self.root)},
            {"model": "--bad"},
            {"effort": "turbo"},
            {"mode": "unknown"},
            {"prompt": " \t\n"},
            {"attachments": [{"kind": "image"}]},
            {"attachments": "incorrect"},
            {"attachments": [None]},
        ):
            with self.subTest(**changes), self.assertRaises(ValueError):
                self.send(self.make(**changes))
        self.assertFalse(self.mini.attempts)
        jid = self.send(self.make())
        self.finished(jid)
        elsewhere = self.root / "另一个项目"
        elsewhere.mkdir()
        with self.assertRaises(ValueError):
            self.send(self.make(project=str(elsewhere)))
        self.assertEqual(self.mini.attempts, [jid])

    def test_two_targets_keep_commands_and_cancellation_on_original_host(self):
        left, right = FakeMini(), FakeMini()
        left.target, right.target = "alpha", "beta"
        self.mini.for_target = {host.target: host for host in (left, right)}.__getitem__

        def select(host):
            self.client.configure_agents(
                dict(enabled=["claude"], claudeTarget=host.target)
            )

        first, second = self.make(mode="agent"), self.make(mode="agent", sid=uid())
        a, b = first["jid"], second["jid"]
        # Both hosts use the same tool ID. Only beta gets a tool result.
        pending, _ = bash_frames("echo alpha", "")
        command, reply = bash_frames("echo beta", "仅乙收到")
        left.frames[a].append(("running", 170, [init(first["sid"]), pending]))
        left.hold_from[a] = 170
        left.cancel_failures[a].append(left.Offline("cancel offline"))
        right.frames[b].extend(
            [
                ("running", 321, [init(second["sid"]), command]),
                right.Offline("before reply"),
                ("running", 702, [reply]),
                right.Offline("after reply"),
                ("ok", 791, [result(second["sid"], "乙完成")]),
            ]
        )
        right.hold_from[b] = 321

        for host, msg in ((left, first), (right, second)):
            select(host)
            self.send(msg)
            self.client.event(msg["jid"], "run", lambda t: bool(t["blocks"]))
        self.command("cancel", a)  # beta is selected while stopping alpha.
        self.client.event(a, "cancelled")
        select(left)  # beta must still poll, receive and clean up on beta.
        right.hold_from.pop(b)

        stopped = self.finished(a, "cancelled")
        done = self.finished(b)
        for host, jid in ((left, a), (right, b)):
            self.assertEqual(host.attempts, [jid])
            self.assertEqual(list(host.polls), [jid])
            self.assertEqual(host.cleanups, [jid])
        self.assertEqual(left.cancellations, [a, a])
        self.assertEqual(right.cancellations, [])
        self.assertEqual(left.downloads, [])
        self.assertEqual(right.downloads, [b])
        self.assertEqual(right.polls[b][-4:], [321, 321, 702, 702])
        self.assertEqual((stopped["_offset"], done["_offset"]), (170, 791))
        self.assertEqual(self.client.phases(b).count("offline"), 2)
        self.assertEqual(
            [(x["body"], x["state"], x["detail"]) for x in stopped["blocks"]],
            [("echo alpha", "stopped", "")],
        )
        self.assertEqual([x["body"] for x in done["blocks"]], ["echo beta", "乙完成"])
        self.assertEqual(done["blocks"][0]["detail"], "仅乙收到")

    def test_upgrade_legacy_journals_replays_before_ready_and_only_polls_original_job(self):
        # Hand-written old records, with neither provider nor team/target metadata.
        # The accepted job already exists remotely. No send command is needed.
        old, jid = uid(), uid()
        native = str(uuid.UUID(hex=self.sid))

        def checkpoint(job, started, text, done):
            path = self.record(job)
            path.parent.mkdir()
            row = dict(
                jid=job, sid=self.sid, project=str(self.project), mode="ask",
                prompt="已完成的旧问题" if done else "老任务", model="sonnet", effort="high",
                auto=False, attachments=[], started=started, accepted=started + 1,
                ended=started + 2 if done else 0, phase="done" if done else "run",
                error="", liveModel="claude-test", native=native, files=[], conflicts=[],
                written=[], merge="none", mergeError="", branch="", fileCount=0, byteCount=0,
                inputTokens=0, outputTokens=0, cachedTokens=0, writeTokens=0, duration=0, steps=0,
                blocks=[dict(id="m/0", kind="text", body=text, name="", state="ok", detail="")],
                _mid="m", _seq=1, _attempted=True, _initialized=True, _result=done,
                _step="done" if done else "poll", _offset=409, _batches={},
            )
            path.write_text(json.dumps(row, ensure_ascii=False))

        checkpoint(jid, 33, "接上", False)
        checkpoint(old, 11, "往期正文", True)
        self.mini.frames[jid].append(("ok", 850, [
            stream("content_block_delta", index=0, delta={"type": "text_delta", "text": "原文"}),
            result(self.sid, "接上原文"),
        ]))
        for phase in ("run", "done"):
            self.restart()
            turn = self.finished(jid)
            events = self.client.history
            ready = next(i for i, event in enumerate(events) if event["kind"] == "ready")
            replay = [event["turn"] for event in events[:ready] if event["kind"] == "turn"]
            self.assertEqual([(row["jid"], row["phase"]) for row in replay], [(old, "done"), (jid, phase)])
            self.assertEqual(replay[0]["blocks"][0]["body"], "往期正文")
            self.assertEqual([b["body"] for b in turn["blocks"]], ["接上原文"])
            self.assertEqual((turn["provider"], turn["native"], turn["started"], turn["accepted"]),
                             ("claude", native, 33, 34))
            self.assertEqual(set(self.client.turns), {old, jid})
            self.assertEqual(json.loads(self.record(jid).read_text())["_offset"], 850)
            self.assertEqual(self.mini.polls, {jid: [409]})
            self.assertEqual(self.mini.attempts, [])


if __name__ == "__main__":
    unittest.main()


class LegacyProbe(LegacyProbeMixin, Probe):
    pass
