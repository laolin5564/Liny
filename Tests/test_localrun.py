"""Local process recovery tests. Only disposable, synthetic CLI programs run."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import localrun as lr


ENGINE = r"""
import os, sys, json
from pathlib import Path
import localrun
stage = Path(sys.argv[2])
if sys.argv[1] == '--local-worker':
    sys.exit(localrun.worker(stage))
if sys.argv[1] == '--dispatch':
    d=json.loads((stage/'fixture').read_bytes())
    localrun.LocalRunner(stage.parent.parent).dispatch(stage.name,d['sid'],stage/'base',d['msg'],d['opts'])
    os._exit(83) # the engine vanishes immediately after Popen
sys.exit(2)
"""

PROVIDER = r"""
import os, signal, json, sys, tempfile, subprocess, time
from pathlib import Path

class PublicError(RuntimeError):
    pass

def run(workspace, stage, message, options, emit, cancelled):
    case = options['model']
    with (stage/'calls').open('a') as f:
        print(json.dumps(dict(
            directory=str(workspace), args=sys.argv,
            native=options['native'], resume=options['resume'],
            pid=os.getpid(), pgid=os.getpgrp(), tmp=tempfile.gettempdir(),
            text=message['message']['content'][-1]['text']
        )),file=f)
    emit(dict(type='system',subtype='init',model=case,session_id='fixture-session',
        account='SECRET_NOT_FOR_CLIENT'))
    if case=='crash':
        with (stage/'.local/events').open('ab') as f:
            f.write(b'{"type":"partial')
        os._exit(19)
    if case=='exception':
        raise RuntimeError('SECRET_NOT_FOR_CLIENT')
    if case=='public':
        raise PublicError('请先登录测试智能体。')
    if case=='missing-result':
        return
    if case=='error':
        emit(dict(type='result', subtype='error', is_error=True, result='模拟执行失败',stderr='SECRET_NOT_FOR_CLIENT'))
        return
    if case=='empty':
        emit(dict(type='result'))
        return
    if case=='large':
        for text in ('图'*400000, '第二条'):
            emit(dict(type='assistant',message={'content':[{'type':'text','text':text}]}))
    if case=='stop-signal':
        os.kill(os.getpid(),signal.SIGTERM)
    if case=='stop-signal-burst':
        subprocess.run([sys.executable,'-c',
            'import os,signal,sys\nfor _ in range(3000):\n for s in (signal.SIGTERM,signal.SIGINT): os.kill(int(sys.argv[1]),s)',
            str(os.getpid())],check=True)
    binary=stage.parent.parent/'fake-cli'
    p=subprocess.Popen([str(binary),str(stage),case],stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,
        cwd=workspace,start_new_session=True)
    try:
        while p.poll() is None:
            if cancelled():
                if os.getpgid(p.pid)==p.pid:
                    os.killpg(p.pid,signal.SIGTERM)
                p.wait(timeout=3)
                (stage/'cancel-observed').touch()
                return
            time.sleep(0.015)
        if p.returncode:
            raise RuntimeError('SECRET_NOT_FOR_CLIENT')
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()
    emit(dict(type='assistant',message={'content':[{'type':'text','text':'测试完成 🌲'}]}))
    emit(dict(type='result',subtype='success',is_error=False,result='测试完成 🌲',session_id='fixture-session'))
    if case=='late-error':
        raise RuntimeError('SECRET_NOT_FOR_CLIENT')
"""

CLI = r"""
import os, sys, time
from pathlib import Path
stage,case=Path(sys.argv[1]),sys.argv[2]
(stage/'cli').write_text(f'{os.getpid()} {os.getpgrp()}')
if case=='wait':
    deadline=time.monotonic()+12
    while not (stage/'release').exists():
        if time.monotonic()>=deadline:
            sys.exit(8)
        time.sleep(.015)
if case=='bad-output':
    Path('bad').symlink_to(stage/'turn.json')
Path('new.txt').write_text('new '+Path('项目 文件').read_text())
Path('项目 文件').write_text('edited')
"""


class LocalRunTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="MiniCode 本机 & CLI ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.runner = lr.LocalRunner(self.root)
        self.sid = uuid4().hex
        self.backend = self.root / "source"
        self.backend.mkdir()
        # Make an isolated engine with a fake provider in the import path.
        # Running these tests can never resolve the user's actual provider.
        for name in ("localrun.py", "control_bridge.py", "mergekit.py", "provider_registry.py", "provider_plugins.py", "provider_stream.py"):
            shutil.copy2(Path(lr.__file__).with_name(name), self.backend / name)
        (self.backend / "engine.py").write_text(ENGINE)
        (self.backend / "provider_cli.py").write_text(PROVIDER)
        binary = self.root / "fake-cli"
        binary.write_text("#!" + sys.executable + "\n" + CLI)
        binary.chmod(0o700)
        self.enterContext(
            patch.object(lr, "__file__", str(self.backend / "localrun.py"))
        )
        self.stage = self.new_stage("first")
        self.msg = {
            "type": "user",
            "message": {
                "role": "user",
                "content": [{"type": "text", "text": "私密消息\n第二行"}],
            },
        }

    def new_stage(self, text="second"):
        stage = self.root / "Runs" / uuid4().hex
        base = stage / "base"
        base.mkdir(parents=True)
        (base / "项目 文件").write_text(text)
        (base / "项目 文件").chmod(0o755)
        (base / "alias").symlink_to("项目 文件")
        (base / "empty").mkdir()
        (stage / "turn.json").write_text("engine record")
        return stage

    def opts(self, case="normal", **kw):
        return (
            dict(
                provider="codex",
                mode="edit",
                model=case,
                effort="",
                native="",
                resume=False,
            )
            | kw
        )

    def send(self, stage, case="normal", sid=None, **kw):
        return self.runner.dispatch(
            stage.name, sid or self.sid, stage / "base", self.msg, self.opts(case, **kw)
        )

    def events(self, stage, offset=0):
        return self.runner.poll(stage.name, offset)

    def wait_for(self, predicate):
        limit = time.monotonic() + 8
        while time.monotonic() < limit:
            if value := predicate():
                return value
            time.sleep(0.02)
        self.fail("模拟进程未按期进入预期状态。")

    def finish(self, stage, expected="ok", offset=0):
        def check():
            response = self.events(stage, offset)
            return response if response[0] not in {"starting", "running"} else None

        state, pos, frames = self.wait_for(check)
        self.assertEqual(state, expected, frames[-1] if frames else "")
        self.assertEqual(self.events(stage, pos), (state, pos, []))
        return frames

    def calls(self, stage):
        return [json.loads(line) for line in (stage / "calls").read_text().splitlines()]

    def test_watch_unavailable_keeps_the_original_interrupt(self):
        signal = lr.Interrupt()
        signal.set()
        with patch.object(lr, "select", object()):
            self.assertFalse(lr.wait_for_progress(self.stage, 0, [], signal, .5))
        with patch.object(lr.select, "kqueue", side_effect=OSError, create=True):
            self.assertFalse(lr.wait_for_progress(self.stage, 0, [], signal, .5))
        self.assertTrue(signal.wait(0))
        self.assertFalse(lr.wait_for_progress(self.stage, 0, [], threading.Event(), .5))

    @unittest.skipUnless(hasattr(lr.select, "kqueue"), "requires kqueue")
    def test_watch_wakes_for_creation_append_stop_and_final_replacement(self):
        stage = self.stage
        work = stage / ".local"
        work.mkdir()
        record = stage / ".local.json"
        lr._save(record, {"state": "running"})
        stream = work / "events"
        signal = lr.Interrupt()
        original = lr.select.kqueue
        armed = threading.Event()

        class Queue:
            def __init__(self):
                self.inner = original()

            def close(self):
                self.inner.close()

            def control(self, changes, limit, timeout):
                if timeout:
                    armed.set()
                return self.inner.control(changes, limit, timeout)

        def wait(change, batch=()):
            offset = stream.stat().st_size if stream.exists() else 0
            armed.clear()
            with ThreadPoolExecutor(max_workers=1) as pool:
                ready = pool.submit(lr.wait_for_progress, stage, offset, batch, signal, 3)
                self.assertTrue(armed.wait(1))
                change()
                self.assertTrue(ready.result(timeout=1))
            self.assertIsNone(signal._writer)
            self.assertFalse(signal.is_set())

        def append():
            with stream.open("ab") as file:
                file.write(b'{}\n')

        with patch.object(lr.select, "kqueue", Queue):
            wait(append)
            wait(append, [{"type": "system"}])
            wait(append, [{"type": "stream_event", "event": {"type": "message_start"}}])
            wait(signal.set)
            wait(lambda: lr._save(record, {"state": "ok"}), [{"type": "assistant"}])

    @unittest.skipUnless(hasattr(lr.select, "kqueue"), "requires kqueue")
    def test_watch_registration_gap_partial_tail_and_fallback_after_failure(self):
        work = self.stage / ".local"
        work.mkdir()
        record = self.stage / ".local.json"
        lr._save(record, {"state": "running"})
        stream = work / "events"
        signal = lr.Interrupt()
        # The worker can append or finish after poll but before the wait starts.
        stream.write_bytes(b'{}\n')
        with patch.object(signal, "_wait", wraps=signal._wait) as block:
            self.assertTrue(lr.wait_for_progress(self.stage, 0, [], signal, .1))
            block.assert_not_called()
            # The last byte alone misses a complete row preceding an incomplete one.
            stream.write_bytes(b'{}\n{}\n{"part')
            self.assertTrue(lr.wait_for_progress(self.stage, 3, [], signal, .1))
            block.assert_not_called()
            stream.write_bytes(b'{"part')
            self.assertTrue(lr.wait_for_progress(self.stage, 0, [], signal, .02))
            block.assert_called_once()
            block.reset_mock()
            lr._save(record, {"state": "cancelled"})
            self.assertTrue(lr.wait_for_progress(self.stage, 0, [], signal, .1))
            block.assert_not_called()
        lr._save(record, {"state": "running"})
        with patch.object(lr.os, "set_blocking", side_effect=OSError):
            self.assertFalse(lr.wait_for_progress(self.stage, 0, [], signal, .1))
        self.assertIsNone(signal._writer)
        signal.set()
        self.assertTrue(lr.wait_for_progress(self.stage, 0, [], signal, 1))
        self.assertFalse(signal.is_set())

    def test_engine_force_quit_resume_and_duplicate_dispatch(self):
        stage = self.stage
        (stage / "fixture").write_text(
            json.dumps(dict(sid=self.sid, msg=self.msg, opts=self.opts("wait")))
        )
        child = subprocess.run(
            [
                sys.executable,
                "-B",
                str(self.backend / "engine.py"),
                "--dispatch",
                str(stage),
            ],
            timeout=6,
        )
        self.assertEqual(child.returncode, 83)
        self.runner = lr.LocalRunner(self.root)
        self.wait_for(lambda: (stage / "cli").exists())
        with patch.object(lr, "_record", wraps=lr._record) as record:
            state, offset, batch = self.events(stage)
            record.assert_called_once_with(stage / ".local")
        self.assertEqual(state, "running")
        self.assertEqual([x["type"] for x in batch], ["system"])
        self.send(stage)
        with self.assertRaises(RuntimeError):
            self.runner.cleanup(stage.name)
        (stage / "release").touch()
        tail = self.finish(stage, offset=offset)
        self.assertEqual([x["type"] for x in tail], ["assistant", "result"])
        self.assertEqual(self.events(stage)[2], batch + tail)
        self.assertEqual(tail[-1]["result"], "测试完成 🌲")
        (call,) = self.calls(stage)
        self.assertEqual(call["pid"], call["pgid"])
        self.assertEqual(call["text"], "私密消息\n第二行")
        self.assertNotIn("私密消息", str(call["args"]))
        self.assertEqual(Path(call["tmp"]), stage / ".local/tmp")
        self.assertEqual((stage / ".local").stat().st_mode & 0o777, 0o700)
        self.assertFalse((stage / ".local/request").exists())
        self.assertEqual((stage / "base/项目 文件").read_text(), "first")

    def test_dispatch_race_cleanup_and_tombstone(self):
        stage = self.stage
        with ThreadPoolExecutor(max_workers=5) as pool:
            list(pool.map(lambda _: self.send(stage), range(8)))
        self.finish(stage)
        self.runner.download(stage.name, stage / "result")
        with self.assertRaises(ValueError):
            self.runner.download(stage.name, stage / "result")
        self.runner.cleanup(stage.name)
        self.runner.cleanup(stage.name)
        self.assertFalse((stage / ".local").exists())
        self.assertEqual((stage / "turn.json").read_text(), "engine record")
        self.assertEqual((stage / "result/new.txt").read_text(), "new first")
        self.assertEqual((stage / "result/alias").readlink(), Path("项目 文件"))
        self.assertTrue((stage / "result/empty").is_dir())
        self.assertTrue((stage / "result/项目 文件").stat().st_mode & 0o100)
        self.send(stage)
        self.assertEqual(len(self.calls(stage)), 1)
        self.assertEqual(self.events(stage), ("ok", 0, []))

    def test_same_sid_lock_fixed_directory_and_late_collection(self):
        first, second = self.stage, self.new_stage()
        self.send(first, "wait")
        self.wait_for(lambda: (first / "cli").exists())
        self.send(second, "wait", native="fixture-session", resume=True)
        self.wait_for(lambda: self.events(second)[0] == "running")
        self.assertFalse((second / "calls").exists())
        (first / "release").touch()
        self.finish(first)
        self.wait_for(lambda: (second / "cli").exists())
        a, b = self.calls(first)[0], self.calls(second)[0]
        self.assertEqual(a["directory"], b["directory"])
        self.assertTrue(b["resume"])
        self.assertEqual(b["native"], "fixture-session")
        self.runner.download(first.name, first / "result")
        self.runner.cleanup(first.name)
        self.assertEqual((Path(b["directory"]) / "项目 文件").read_text(), "second")
        (second / "release").touch()
        self.finish(second)
        self.runner.download(second.name, second / "result")
        self.assertEqual((first / "result/new.txt").read_text(), "new first")
        self.assertEqual((second / "result/new.txt").read_text(), "new second")

    def test_cancellation_only_notifies_original_process(self):
        first, second = self.stage, self.new_stage()
        self.send(first, "wait")
        self.send(second, "wait", sid=uuid4().hex, provider="grok")
        for stage in (first, second):
            self.wait_for(lambda: (stage / "cli").exists())
            pid, pgid = (stage / "cli").read_text().split()
            self.assertEqual(pid, pgid)
            self.assertNotEqual(int(pgid), self.calls(stage)[0]["pgid"])
        self.assertFalse(self.runner.steer(second.name, uuid4().hex, self.msg))
        # An untrusted or reused PID in a previous file never selects a target.
        (first / ".local/worker.pid").write_text(str(self.calls(second)[0]["pid"]))
        (first / ".local/cli.pid").write_text(pid)
        with patch.object(os, "kill", side_effect=AssertionError), patch.object(
            os, "killpg", side_effect=AssertionError
        ):
            self.assertEqual(self.runner.cancel(first.name), "cancelled")
            self.assertEqual(self.runner.cancel(first.name), "cancelled")
            self.assertFalse(self.runner.steer(first.name, uuid4().hex, self.msg))
        self.finish(first, "cancelled")
        self.assertTrue((first / "cancel-observed").exists())
        self.assertEqual(self.events(second)[0], "running")
        (second / "release").touch()
        self.finish(second)
        with self.assertRaises(RuntimeError):
            self.runner.download(first.name, first / "result")

    def test_cancel_waiting_for_same_sid_and_predispatch(self):
        self.send(self.stage, "wait")
        self.wait_for(lambda: (self.stage / "cli").exists())
        for dispatched in (False, True):
            stage = self.new_stage()
            if dispatched:
                self.send(stage)
            self.assertEqual(self.runner.cancel(stage.name), "cancelled")
            self.send(stage)
            self.finish(stage, "cancelled")
            self.assertFalse((stage / "calls").exists())
        (self.stage / "release").touch()
        self.finish(self.stage)

    def test_crash_partial_tail_does_not_relaunch_or_duplicate_result(self):
        self.send(self.stage, "crash")
        self.runner = lr.LocalRunner(self.root)
        batch = self.finish(self.stage, "interrupted")
        self.assertEqual([x["type"] for x in batch], ["system", "result"])
        self.assertTrue(batch[-1]["is_error"])
        self.send(self.stage)
        self.assertEqual(len(self.calls(self.stage)), 1)
        path = Path(self.calls(self.stage)[0]["directory"])
        self.runner.cleanup(self.stage.name)
        self.assertFalse(path.exists())

    def test_missing_claim_launch_failure_and_no_replay(self):
        self.assertEqual(self.events(self.stage), ("missing", 0, []))
        with patch.object(
            lr, "_spawn", side_effect=OSError("SECRET_NOT_FOR_CLIENT")
        ) as spawn:
            self.send(self.stage)
            self.send(self.stage)
            self.assertEqual(spawn.call_count, 1)
        batch = self.finish(self.stage, "interrupted")
        self.assertNotIn("SECRET_NOT_FOR_CLIENT", str(batch))
        other = self.new_stage()
        (other / ".local").mkdir()
        self.send(other)
        self.assertTrue(self.finish(other, "interrupted")[-1]["is_error"])
        self.assertFalse((other / "calls").exists())

    def test_public_errors_missing_result_and_private_failures(self):
        for case in (
            "public",
            "exception",
            "error",
            "missing-result",
            "late-error",
            "stop-signal",
        ):
            with self.subTest(case=case):
                stage = self.new_stage()
                self.send(stage, case)
                frames = self.finish(
                    stage, "cancelled" if case == "stop-signal" else "interrupted"
                )
                self.assertTrue(frames[-1]["is_error"])
                self.assertEqual(sum(f["type"] == "result" for f in frames), 1)
                self.assertNotIn("SECRET_NOT_FOR_CLIENT", str(frames))
                if case == "public":
                    self.assertEqual(frames[-1]["result"], "请先登录测试智能体。")
                with self.assertRaises(RuntimeError):
                    self.runner.download(stage.name, stage / "result")

    def test_overlapping_stop_signals_never_hang_the_worker(self):
        def release():
            # A hung worker ignores every signal it can handle.
            if lr._alive(self.stage / ".local"):
                os.kill(self.calls(self.stage)[0]["pid"], signal.SIGKILL)

        self.addCleanup(release)
        self.send(self.stage, "stop-signal-burst")
        self.assertTrue(self.finish(self.stage, "cancelled")[-1]["is_error"])
        self.assertFalse(lr._alive(self.stage / ".local"))

    def test_poll_large_utf8_boundary_and_ask_never_publishes(self):
        self.send(self.stage, "large", mode="ask", provider="agy")
        first = self.wait_for(
            lambda: next((x for x in [self.events(self.stage)] if len(x[2]) >= 2), None)
        )
        self.assertEqual(first[0], "running")
        self.assertEqual(first[2][-1]["message"]["content"][0]["text"], "图" * 400000)
        tail = self.finish(self.stage, offset=first[1])
        self.assertEqual(tail[0]["message"]["content"][0]["text"], "第二条")
        self.assertFalse((self.stage / ".local/output").exists())
        with self.assertRaises(RuntimeError):
            self.runner.download(self.stage.name, self.stage / "result")

    def test_control_and_snapshot_links_never_follow_outside_paths(self):
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "keep").write_text("keep")
        for target in (self.stage / ".local-lock", self.stage / ".local"):
            target.symlink_to(outside)
            with self.assertRaises((ValueError, OSError)):
                self.send(self.stage)
            target.unlink()
        (self.stage / "base/escape").symlink_to(outside / "keep")
        self.send(self.stage)
        self.finish(self.stage, "interrupted")
        self.assertFalse((self.stage / "calls").exists())
        other = self.new_stage()
        self.send(other, "bad-output")
        self.finish(other)
        with self.assertRaises(ValueError):
            self.runner.download(other.name, other / "result")
        self.assertFalse((other / "result").exists())
        self.assertEqual((outside / "keep").read_text(), "keep")
        self.assertEqual((other / "turn.json").read_text(), "engine record")

    def test_unknown_workspace_is_not_erased(self):
        path = self.root / "LocalSessions/codex" / self.sid / "workspace"
        path.mkdir(parents=True)
        (path / "keep").touch()
        self.send(self.stage)
        self.finish(self.stage, "interrupted")
        self.runner.cleanup(self.stage.name)
        self.assertTrue((path / "keep").exists())

    def test_ids_paths_offsets_and_frozen_launch(self):
        for bad in ("../" + self.stage.name, "A" * 32, "", None):
            with self.assertRaises(ValueError):
                self.runner.cancel(bad)
            with self.assertRaises(ValueError):
                self.runner.steer(self.stage.name, bad, self.msg)
        for bad in (True, None, -1, 0.5):
            with self.assertRaises(ValueError):
                self.runner.poll(self.stage.name, bad)
        with self.assertRaises(ValueError):
            self.runner.dispatch(
                self.stage.name, self.sid, self.root, self.msg, self.opts()
            )
        with self.assertRaises(ValueError):
            self.send(self.stage, provider="claude")
        with patch.object(sys, "frozen", True, create=True), patch.object(
            lr.subprocess, "Popen"
        ) as popen:
            self.send(self.stage)
            (argv,) = popen.call_args.args
            self.assertEqual(argv, [sys.executable, "--local-worker", str(self.stage)])
            self.assertTrue(popen.call_args.kwargs["start_new_session"])
            self.assertEqual(
                popen.call_args.kwargs["env"]["PYINSTALLER_RESET_ENVIRONMENT"], "1"
            )
            self.assertEqual(len(popen.call_args.kwargs["pass_fds"]), 1)


if __name__ == "__main__":
    unittest.main()
