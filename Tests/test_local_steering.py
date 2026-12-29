"""Run the detached LocalRunner against isolated Gemini and Grok executables."""

import json
import os
import sys
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import localrun


CLI = r"""
import json, os, re, signal, sys, time, uuid
from pathlib import Path

args = sys.argv[1:]
agy = Path(sys.argv[0]).name == "agy"
model = "gemini-demo" if agy else "grok-build"
# Discovery never treats an undocumented Grok positional argument as a command.
if not agy and args == ["--help"]:
    print("Commands:\n  login  Sign in\n  models  List models")
    sys.exit(0)
if agy and args == ["login", "--help"]:
    print("Flags:\n  --status  Check authentication")
    sys.exit(0)
if agy and args == ["login", "--status"]:
    print("Logged in with Google")
    sys.exit(0)
if args == ["models"]:
    print("gemini-demo Gemini Demo" if agy else "grok-build")
    sys.exit(0)

def option(flag):
    return args[args.index(flag) + 1] if flag in args else ""

def emit(**data):
    print(json.dumps(data), flush=True)

def result(answer):
    if agy:
        emit(event="result", result=dict(status="SUCCESS", conversation_id=native,
                                         response=answer))
    else:
        emit(type="text", data=answer)
        emit(type="end", stopReason="EndTurn", sessionId=native)

def interrupted(*_):
    # A CLI may try to finish while its replacement is starting.
    result("obsolete response")
    sys.exit(0)

if agy:
    prompt = json.load(sys.stdin)["message"]["content"]
    resume = option("--conversation")
    native = resume or str(uuid.uuid4())
else:
    prompt = Path(option("--prompt-file")).read_text()
    resume = option("--resume")
    native = resume or option("--session-id")
assert "synthetic-" not in str(args)
instructions = re.findall(r"synthetic-(\w+)", prompt)
step = instructions[-1]
progress = Path("progress.txt")
before = progress.read_text()
with (Path.home() / "calls").open("a") as log:
    print(json.dumps(dict(step=step, instructions=instructions,
                          before=before, cwd=str(Path.cwd()),
                          resume=resume, native=native, pid=os.getpid())), file=log)
if step == "fail":
    print("private-diagnostics", file=sys.stderr)
    sys.exit(9)
if step == "wrong":
    native = str(uuid.uuid4())
signal.signal(signal.SIGTERM, interrupted)
if agy:
    emit(event="init", conversation_id=native, init=dict(model=model))
if step == "abort":
    sys.exit(1)
if agy:
    emit(event="step_update", step_update=dict(
        step_index=0, step_type="user_input", state="DONE", conversation_id=native))
progress.write_text(before + "/" + step)
if agy:
    emit(event="step_update", step_update=dict(
        step_index=1, step_type="tool", state="DONE", conversation_id=native,
        tool_name="write_file", tool_info=dict(parameters=dict(Path=progress.name),
                                                output=step)))
elif step == "wrong":
    # Grok names its session only at the end. Any text before that is progress.
    emit(type="end", stopReason="EndTurn", sessionId=native)
    sys.exit(0)
else:
    emit(type="thought", data="private-diagnostics")
    emit(type="text", data=f"[{step}]")
if step == "silent":
    # Grok does not report a command. All one sees is that nothing is printed.
    time.sleep(1.2)
    progress.write_text(progress.read_text() + "/settled")
if step in ("first", "change", "silent"):
    until = time.monotonic() + 30
    while time.monotonic() < until:
        if not agy:
            emit(type="text", data=".")
        time.sleep(0.05)
    result("obsolete response")
else:
    result("final response")
"""


def message(step):
    return {
        "type": "user",
        "message": {
            "role": "user",
            "content": [{"type": "text", "text": "synthetic-" + step}],
        },
    }


def arrived(batch, step):
    """Whether the worker showed this step. Grok reports text only, not its tools."""
    said = "".join(
        f["event"]["delta"]["text"] for f in batch
        if f["type"] == "stream_event" and f["event"]["type"] == "content_block_delta"
    )
    return f"[{step}]" in said or any(
        f["type"] == "user" and f["message"]["content"][0].get("content") == step
        for f in batch
    )


class LocalSteeringTests(unittest.TestCase):
    def start(self, provider, step="first"):
        home = Path(
            self.enterContext(TemporaryDirectory(prefix="本机 引导 "))
        ).resolve()
        cli = home / ".local/bin" / provider
        cli.parent.mkdir(parents=True)
        cli.write_text("#!" + sys.executable + "\n" + CLI)
        cli.chmod(0o700)
        self.runner = localrun.LocalRunner(home)
        self.jid = uuid4().hex
        self.stage = home / "Runs" / self.jid
        base = self.stage / "base"
        base.mkdir(parents=True)
        (base / "progress.txt").write_text("base")
        env = dict(HOME=str(home), PATH="/usr/bin:/bin", PYTHONUTF8="1")
        with patch.dict(os.environ, env, clear=True):
            self.runner.dispatch(
                self.jid,
                uuid4().hex,
                base,
                message(step),
                dict(provider=provider, mode="edit", steer=True),
            )
        self.addCleanup(self.close_job, self.runner, self.jid)
        self.wait_step(step)
        return home

    def close_job(self, runner, jid):
        runner.cancel(jid)
        until = time.monotonic() + 6
        while runner.poll(jid, 0)[0] in {"starting", "running"}:
            self.assertLess(time.monotonic(), until)
            time.sleep(0.02)
        runner.cleanup(jid)

    def calls(self):
        path = self.stage.parent.parent / "calls"
        return [json.loads(row) for row in path.read_text().splitlines()]

    def wait_step(self, step):
        until = time.monotonic() + 8
        while True:
            state, offset, batch = self.runner.poll(self.jid, 0)
            if state not in {"starting", "running"}:
                self.assertEqual(state, step, batch[-1:])
                self.assertEqual(
                    self.runner.poll(self.jid, offset), (state, offset, [])
                )
                self.assertEqual([f["type"] for f in batch].count("result"), 1)
                self.assertEqual(batch[-1]["type"], "result")
                self.assertNotIn("obsolete response", str(batch))
                self.assertNotIn("synthetic-", str(batch))
                self.assertNotIn("private-diagnostics", str(batch))
                return batch
            if arrived(batch, step):
                self.assertNotIn("result", [f["type"] for f in batch])
                return batch
            self.assertLess(time.monotonic(), until, (step, batch[-3:]))
            time.sleep(0.02)

    def test_interrupt_and_resume_same_session_and_copy_in_order(self):
        for provider in ("agy", "grok"):
            with self.subTest(provider=provider):
                home = self.start(provider)
                first, second = uuid4().hex, uuid4().hex
                self.assertTrue(self.runner.steer(self.jid, first, message("change")))
                self.wait_step("change")
                self.runner = localrun.LocalRunner(home)
                self.assertTrue(self.runner.steer(self.jid, first, message("wrong")))
                self.assertTrue(self.runner.steer(self.jid, second, message("finish")))
                events = self.wait_step("ok")
                # An engine can lose the enqueue receipt and replay before polling
                # the final acknowledgements, after the worker sealed the inbox.
                self.runner = localrun.LocalRunner(home)
                self.assertTrue(self.runner.steer(self.jid, second, message("wrong")))
                self.assertEqual(self.runner.poll(self.jid, 0)[2], events)
                self.assertEqual(
                    [f for f in events if f["type"] == "steer_ack"],
                    [
                        dict(type="steer_ack", id=mid, accepted=True)
                        for mid in (first, second)
                    ],
                )
                self.assertIn("final response", str(events))
                tools = [
                    block
                    for event in events
                    for block in event.get("message", {}).get("content", [])
                    if block["type"] in {"tool_use", "tool_result"}
                ]
                ids = [b["id"] for b in tools if b["type"] == "tool_use"]
                self.assertEqual(len(set(ids)), 3 if provider == "agy" else 0)
                self.assertEqual(
                    [b["tool_use_id"] for b in tools if b["type"] == "tool_result"],
                    ids,
                )
                calls = self.calls()
                self.assertEqual(
                    [c["step"] for c in calls], ["first", "change", "finish"]
                )
                self.assertEqual(
                    [c["before"] for c in calls],
                    ["base", "base/first", "base/first/change"],
                )
                native = calls[0]["native"]
                self.assertEqual([c["resume"] for c in calls], ["", native, native])
                self.assertEqual(events[-1]["session_id"], native)
                self.assertEqual(len({c["cwd"] for c in calls}), 1)
                self.assertEqual(len({c["pid"] for c in calls}), 3)
                self.assertEqual(list((home / "Runs").iterdir()), [self.stage])
                self.assertFalse(
                    self.runner.steer(self.jid, uuid4().hex, message("fail"))
                )
                self.runner.download(self.jid, self.stage / "result")
                self.assertEqual(
                    (self.stage / "result/progress.txt").read_text(),
                    "base/first/change/finish",
                )
                self.assertEqual((self.stage / "base/progress.txt").read_text(), "base")

    def test_silent_command_settles_before_grok_is_redirected(self):
        self.start("grok", "silent")
        time.sleep(0.4)
        self.assertTrue(self.runner.steer(self.jid, uuid4().hex, message("finish")))
        self.wait_step("ok")
        self.assertEqual(
            [(c["step"], c["before"]) for c in self.calls()],
            [("silent", "base"), ("finish", "base/silent/settled")],
        )

    def test_consecutive_inputs_survive_one_or_two_resumes(self):
        for provider in ("agy", "grok"):
            with self.subTest(provider=provider):
                self.start(provider)
                mids = sorted([uuid4().hex, uuid4().hex], reverse=True)
                for mid, step in zip(mids, ["change", "finish"], strict=True):
                    self.assertTrue(self.runner.steer(self.jid, mid, message(step)))
                events = self.wait_step("ok")
                self.assertEqual(
                    [
                        (f["id"], f["accepted"])
                        for f in events
                        if f["type"] == "steer_ack"
                    ],
                    [(mid, True) for mid in mids],
                )
                first, *resumes = self.calls()
                self.assertTrue(all(c["resume"] == first["native"] for c in resumes))
                seen = [
                    step
                    for c in resumes
                    for step in c["instructions"]
                    if step != "first"
                ]
                self.assertEqual(seen, ["change", "finish"])

    def test_failed_or_wrong_session_resume_never_acknowledges_or_publishes(self):
        for provider in ("agy", "grok"):
            for case in ("fail", "abort", "wrong"):
                with self.subTest(provider=provider, case=case):
                    self.start(provider)
                    self.assertTrue(
                        self.runner.steer(self.jid, uuid4().hex, message(case))
                    )
                    events = self.wait_step("interrupted")
                    self.assertFalse(
                        any(
                            f.get("accepted")
                            for f in events
                            if f["type"] == "steer_ack"
                        )
                    )
                    self.assertTrue(events[-1]["is_error"])
                    with self.assertRaises(RuntimeError):
                        self.runner.download(self.jid, self.stage / "result")

    def test_refused_input_keeps_running_and_stop_does_not_resume(self):
        for provider in ("agy", "grok"):
            with self.subTest(provider=provider):
                self.start(provider)
                self.assertFalse(
                    self.runner.steer(
                        self.jid, uuid4().hex, {"message": {"content": []}}
                    )
                )
                if provider == "grok":
                    image = {"type": "image", "source": {"media_type": "image/png"}}
                    with self.assertRaisesRegex(ValueError, "图片"):
                        self.runner.steer(
                            self.jid, uuid4().hex, {"message": {"content": [image]}}
                        )
                self.assertEqual(self.runner.cancel(self.jid), "cancelled")
                self.assertFalse(
                    self.runner.steer(self.jid, uuid4().hex, message("change"))
                )
                events = self.wait_step("cancelled")
                self.assertNotIn("steer_ack", [f["type"] for f in events])
                self.assertEqual(len(self.calls()), 1)
