"""Control bridge tests using real worker processes and strict receipts."""

from __future__ import annotations

import contextlib
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import unittest
import uuid
from collections import Counter
from pathlib import Path
from unittest import mock

BACKEND = Path(__file__).resolve().parents[1] / "Backend"
if str(BACKEND) not in sys.path:
    sys.path.insert(0, str(BACKEND))

import control_bridge
import localrun

TEST_FILE = Path(__file__).resolve()
BASE_FIELDS = tuple(f for f in control_bridge.BINDING_FIELDS if f != "call_id")


def _id():
    return uuid.uuid4().hex


def _atomic_write(path: Path, data) -> None:
    path = Path(path)
    tmp = path.with_name("." + uuid.uuid4().hex)
    tmp.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def _wait_until(predicate, timeout=8.0, interval=0.02):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    raise AssertionError("等待条件超时。")


def _base_binding(task="task-1", attempt="attempt-1", role="worker", project="proj-1"):
    return {
        "project_id": project,
        "session_id": "sess-1",
        "task_id": task,
        "attempt_id": attempt,
        "role": role,
    }


def _with_call(base: dict, call_id: str) -> dict:
    return {**base, "call_id": call_id}


class RawConn:
    """A raw socket connection that can survive an endpoint replacement."""

    def __init__(self, control_dir: Path):
        endpoint = control_bridge.read_endpoint(Path(control_dir))
        if endpoint is None:
            raise AssertionError("没有可用的控制桥端点。")
        self.endpoint = endpoint
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5.0)
        self.sock.connect(endpoint["path"])
        self.file = self.sock.makefile("rwb", buffering=0)
        self.handshake = json.loads(self.file.readline())

    def send(self, envelope: dict) -> dict:
        self.file.write(
            json.dumps(envelope, ensure_ascii=False).encode("utf-8") + b"\n"
        )
        line = self.file.readline()
        if not line:
            raise AssertionError("连接已关闭，未收到回执。")
        return json.loads(line)

    def close(self):
        with contextlib.suppress(OSError):
            self.file.close()
        with contextlib.suppress(OSError):
            self.sock.close()


class BridgeCase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="liny-bridge-"))
        self.addCleanup(lambda: self._rmtree(self.tmp))
        self.counter = 0
        self._procs: list[subprocess.Popen] = []

    def _rmtree(self, path):
        import shutil

        shutil.rmtree(path, ignore_errors=True)

    def job(self, handler, *, task="task-1", attempt="attempt-1", role="worker"):
        self.counter += 1
        directory = self.tmp / f"job-{self.counter}" / "control"
        base = _base_binding(task=task, attempt=attempt, role=role)
        identity = control_bridge.create_identity(directory, base)
        service = control_bridge.ControlService(
            directory, handler, attempt_token=identity["token"]
        )
        server = control_bridge.BridgeServer(directory, service, identity).start()
        self.addCleanup(server.stop)
        service.set_connection(server.connection)
        return {
            "dir": directory,
            "identity": identity,
            "base": {field: identity[field] for field in BASE_FIELDS},
            "token": identity["token"],
            "service": service,
            "server": server,
        }

    def spawn(self, control_dir: Path, requests: list[dict], *, retry=5.0, token=None):
        self.counter += 1
        out = self.tmp / f"out-{self.counter}.json"
        cfg = self.tmp / f"cfg-{self.counter}.json"
        _atomic_write(
            cfg,
            {
                "control_dir": str(control_dir),
                "requests": requests,
                "out": str(out),
                "retry": retry,
                "attempt_token": token,
            },
        )
        proc = subprocess.Popen(
            [sys.executable, str(TEST_FILE), "--client", str(cfg)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self._procs.append(proc)
        self.addCleanup(self._kill, proc)
        return proc, out

    def _kill(self, proc):
        if proc.poll() is None:
            proc.kill()
            with contextlib.suppress(Exception):
                proc.wait(timeout=2)

    def result(self, proc, out: Path, timeout=10.0):
        stdout, stderr = proc.communicate(timeout=timeout)
        self.assertEqual(
            proc.returncode,
            0,
            f"子进程失败 {proc.returncode}: {stderr.decode('utf-8', 'replace')}",
        )
        return json.loads(Path(out).read_text(encoding="utf-8"))

    def receipts(self, proc, out: Path, timeout=10.0):
        return self.result(proc, out, timeout)["receipts"]

    def wait_file(self, path: Path, timeout=8.0):
        return _wait_until(lambda: path.exists() and path, timeout=timeout)


class ContractTest(BridgeCase):
    def test_identity_roundtrip_errors_and_duplicate(self):
        calls = []

        def handler(action, args, binding):
            calls.append((action, args, dict(binding)))
            if action == "get_workspace":
                return {"root": "/workspace", "seen": args}
            if action == "explode":
                raise RuntimeError("boom")
            if action == "duplicate":
                return {"status": "duplicate", "result": 1, "error": None}
            return {"unknown": action}

        job = self.job(handler, task="task-contract", attempt="attempt-c")
        requests = [
            {
                "op": "request",
                "action": "get_workspace",
                "args": {"query": "项目"},
                "call_id": "call-ok",
            },
            {"op": "request", "action": "explode", "args": {}, "call_id": "call-explode"},
            {"op": "request", "action": "duplicate", "args": {}, "call_id": "call-dup"},
            # Malformed wire requests go through a raw socket, like a remote peer.
            {"op": "raw", "version": 2, "action": "get_workspace", "args": {}, "call_id": "v2"},
            {
                "op": "raw",
                "action": "get_workspace",
                "args": ["not", "an", "object"],
                "call_id": "bad-args",
            },
            {
                "op": "raw",
                "action": "get_workspace",
                "args": {},
                "call_id": "spoof-role",
                "binding_override": {"role": "host"},
            },
            {
                "op": "raw",
                "action": "get_workspace",
                "args": {},
                "call_id": "spoof-task",
                "binding_override": {"task_id": "other-task"},
            },
            {
                "op": "request",
                "action": "get_workspace",
                "args": {"query": "项目"},
                "call_id": "call-ok",
            },
            {
                "op": "request",
                "action": "get_workspace",
                "args": {"query": "不同"},
                "call_id": "call-ok",
            },
        ]
        proc, out = self.spawn(job["dir"], requests)
        receipts = self.receipts(proc, out)
        for receipt in receipts:
            self.assertEqual(
                set(receipt), {"status", "call_id", "result", "error"}
            )
        first = receipts[0]
        self.assertEqual(first["status"], "ok")
        self.assertEqual(first["call_id"], "call-ok")
        self.assertEqual(first["result"], {"root": "/workspace", "seen": {"query": "项目"}})
        self.assertIsNone(first["error"])
        # Engine-bound identity: worker only supplied the business args and call id.
        action, args, binding = calls[0]
        self.assertEqual(action, "get_workspace")
        self.assertEqual(args, {"query": "项目"})
        self.assertEqual(
            binding,
            {
                "project_id": "proj-1",
                "session_id": "sess-1",
                "task_id": "task-contract",
                "attempt_id": "attempt-c",
                "call_id": "call-ok",
                "role": "worker",
            },
        )
        self.assertEqual(receipts[1]["status"], "error")
        self.assertIn("boom", receipts[1]["error"])
        self.assertEqual(receipts[2]["status"], "error")
        self.assertIn("duplicate", receipts[2]["error"])
        self.assertEqual(receipts[3]["status"], "error")
        self.assertIn("版本", receipts[3]["error"])
        self.assertEqual(receipts[4]["status"], "error")
        self.assertEqual(receipts[5]["status"], "error")
        self.assertIn(control_bridge.ERR_BOUND_BY_ENGINE, receipts[5]["error"])
        self.assertEqual(receipts[6]["status"], "error")
        self.assertIn(control_bridge.ERR_BOUND_BY_ENGINE, receipts[6]["error"])
        duplicate = receipts[7]
        self.assertEqual(duplicate["status"], "duplicate")
        self.assertEqual(duplicate["result"], first["result"])
        conflict = receipts[8]
        self.assertEqual(conflict["status"], "error")
        self.assertIn("call_id", conflict["error"])
        # Rejected/malformed/duplicate calls never reach the business handler twice.
        self.assertEqual([item[0] for item in calls], ["get_workspace", "explode", "duplicate"])
        self.assertEqual(receipts[1]["call_id"], "call-explode")
        self.assertEqual(receipts[2]["call_id"], "call-dup")

    def test_receipt_decoder_rejects_malformed_shapes(self):
        for payload in (
            None,
            {},
            {"status": "ok", "call_id": "c", "result": None},
            {"status": "fine", "call_id": "c", "result": None, "error": None},
            {"status": "ok", "call_id": 1, "result": None, "error": None},
            {"status": "ok", "call_id": "c", "result": None, "error": 3},
        ):
            with self.assertRaises(control_bridge.ControlError):
                control_bridge.decode_receipt(payload)


class WaitingTest(BridgeCase):
    def test_live_wait_deferred_continuation_and_duplicate(self):
        started = threading.Event()
        calls = Counter()

        def handler(action, args, binding):
            calls[(action, binding["call_id"])] += 1
            if action == "get_workspace":
                return {"root": "/w"}
            if action == "ask_user":
                started.set()
                return {
                    "status": "waiting",
                    "result": {"questions": args.get("questions", []), "pending": True},
                    "error": None,
                }
            return {"status": "error", "result": None, "error": "unknown"}

        job = self.job(handler)
        proc, out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q1"}]},
                    "call_id": "live-1",
                    "wait": 5,
                }
            ],
        )
        self.assertTrue(started.wait(5), "实时等待请求没有到达引擎。")
        time.sleep(0.15)
        self.assertIsNone(proc.poll(), "等待中的 worker 不应提前退出。")
        # While one worker waits, the engine still accepts another worker request.
        other, other_out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "get_workspace",
                    "args": {"concurrent": True},
                    "call_id": "quick-1",
                }
            ],
        )
        quick = self.receipts(other, other_out, timeout=5)[0]
        self.assertEqual(quick["status"], "ok")
        self.assertEqual(quick["result"], {"root": "/w"})
        self.assertIsNone(proc.poll())
        binding = _with_call(job["base"], "live-1")
        done = job["service"].complete(
            "live-1", binding, result={"answers": [{"id": "q1", "value": "是"}]}
        )
        self.assertEqual(done["status"], "ok")
        live = self.receipts(proc, out)[0]
        self.assertEqual(live["status"], "ok")
        self.assertEqual(live["result"], {"answers": [{"id": "q1", "value": "是"}]})
        self.assertEqual(calls[("ask_user", "live-1")], 1)
        # Duplicate returns the original result without running the handler again.
        dup_proc, dup_out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q1"}]},
                    "call_id": "live-1",
                }
            ],
        )
        duplicate = self.receipts(dup_proc, dup_out)[0]
        self.assertEqual(duplicate["status"], "duplicate")
        self.assertEqual(duplicate["result"], live["result"])
        self.assertEqual(calls[("ask_user", "live-1")], 1)

        # 结束后接续：waiting 立即返回，之后从持久化记录恢复并完成。
        deferred_started = threading.Event()

        def handler2(action, args, binding):
            calls[(action, binding["call_id"])] += 1
            if action == "ask_user":
                deferred_started.set()
                return {"status": "waiting", "result": {"pending": True}, "error": None}
            return {"root": "/w"}

        job2 = self.job(handler2, task="task-deferred", attempt="attempt-d")
        defer_proc, defer_out = self.spawn(
            job2["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q2"}]},
                    "call_id": "defer-1",
                }
            ],
        )
        deferred = self.receipts(defer_proc, defer_out)[0]
        self.assertEqual(deferred["status"], "waiting")
        self.assertEqual(calls[("ask_user", "defer-1")], 1)
        resumer, resume_out = self.spawn(
            job2["dir"],
            [{"op": "resume", "call_id": "defer-1", "wait": 5}],
        )
        time.sleep(0.15)
        self.assertIsNone(resumer.poll(), "接续请求应在等待答复。")
        binding2 = _with_call(job2["base"], "defer-1")
        self.assertEqual(
            job2["service"].complete("defer-1", binding2, result={"answers": ["later"]})[
                "status"
            ],
            "ok",
        )
        resumed = self.receipts(resumer, resume_out)[0]
        self.assertEqual(resumed["status"], "ok")
        self.assertEqual(resumed["result"], {"answers": ["later"]})
        self.assertEqual(calls[("ask_user", "defer-1")], 1)


class IsolationTest(BridgeCase):
    def test_two_jobs_and_two_workers_never_share_receipts(self):
        events = {}
        calls = {}

        def make(job_name):
            events[job_name] = threading.Event()
            calls[job_name] = Counter()

            def handler(action, args, binding):
                calls[job_name][(action, binding["call_id"])] += 1
                if action == "get_workspace":
                    return {"job": job_name, "args": args, "task": binding["task_id"]}
                if action == "ask_user":
                    events[job_name].set()
                    return {"status": "waiting", "result": {"job": job_name}, "error": None}
                return {"status": "error", "result": None, "error": "unknown"}

            return handler

        a = self.job(make("A"), task="task-A", attempt="attempt-A")
        b = self.job(make("B"), task="task-B", attempt="attempt-B")
        pa, oa = self.spawn(
            a["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "shared"}]},
                    "call_id": "shared",
                    "wait": 5,
                },
                {
                    "op": "request",
                    "action": "get_workspace",
                    "args": {"job": "A"},
                    "call_id": "ws",
                },
            ],
        )
        pb, ob = self.spawn(
            b["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "shared"}]},
                    "call_id": "shared",
                    "wait": 5,
                },
                {
                    "op": "request",
                    "action": "get_workspace",
                    "args": {"job": "B"},
                    "call_id": "ws",
                },
            ],
        )
        self.assertTrue(events["A"].wait(5) and events["B"].wait(5))
        time.sleep(0.1)
        # Completing A only must not release B's same call id.
        job_a = _with_call(a["base"], "shared")
        self.assertEqual(
            a["service"].complete("shared", job_a, result={"answer": "A-only"})["status"],
            "ok",
        )
        time.sleep(0.15)
        _wait_until(lambda: pa.poll() is not None, timeout=5)
        self.assertIsNone(pb.poll(), "B 不应收到 A 的答复。")
        job_b = _with_call(b["base"], "shared")
        self.assertEqual(
            b["service"].complete("shared", job_b, result={"answer": "B-only"})["status"],
            "ok",
        )
        ra = self.receipts(pa, oa)
        rb = self.receipts(pb, ob)
        self.assertEqual(ra[0]["result"], {"answer": "A-only"})
        self.assertEqual(rb[0]["result"], {"answer": "B-only"})
        self.assertEqual(ra[1]["result"]["job"], "A")
        self.assertEqual(rb[1]["result"]["job"], "B")
        self.assertEqual(ra[1]["result"]["task"], "task-A")
        self.assertEqual(rb[1]["result"]["task"], "task-B")
        self.assertEqual(calls["A"][("ask_user", "shared")], 1)
        self.assertEqual(calls["B"][("ask_user", "shared")], 1)


class CancelTest(BridgeCase):
    def test_cancel_from_worker_and_engine_releases_waiter(self):
        started = threading.Event()
        calls = Counter()

        def handler(action, args, binding):
            calls[(action, binding["call_id"])] += 1
            if action == "ask_user":
                started.set()
                return {"status": "waiting", "result": {"pending": True}, "error": None}
            return {"root": "/w"}

        job = self.job(handler)
        waiter, wait_out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q"}]},
                    "call_id": "cancel-1",
                    "wait": 10,
                }
            ],
            retry=6,
        )
        self.assertTrue(started.wait(5))
        time.sleep(0.1)
        canceler, cancel_out = self.spawn(
            job["dir"],
            [{"op": "cancel", "call_id": "cancel-1", "reason": "用户停止"}],
        )
        cancelled = self.receipts(canceler, cancel_out)[0]
        self.assertEqual(cancelled["status"], "cancelled")
        self.assertEqual(cancelled["call_id"], "cancel-1")
        self.assertIn("用户停止", cancelled["error"])
        receipt = self.receipts(waiter, wait_out, timeout=5)[0]
        self.assertEqual(receipt["status"], "cancelled")
        self.assertEqual(calls[("ask_user", "cancel-1")], 1)
        binding = _with_call(job["base"], "cancel-1")
        # Cancellation is final: late completion cannot overwrite it.
        late = job["service"].complete("cancel-1", binding, result={"late": True})
        self.assertEqual(late["status"], "cancelled")
        duplicate, dup_out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q"}]},
                    "call_id": "cancel-1",
                }
            ],
        )
        again = self.receipts(duplicate, dup_out)[0]
        self.assertEqual(again["status"], "duplicate")
        self.assertIn("用户停止", again["error"])
        self.assertEqual(calls[("ask_user", "cancel-1")], 1)

    def test_cancel_pending_cancels_all_unfinished_calls(self):
        started = threading.Event()

        def handler(action, args, binding):
            started.set()
            return {"status": "waiting", "result": None, "error": None}

        job = self.job(handler)
        proc, out = self.spawn(
            job["dir"],
            [
                {"op": "request", "action": "ask_user", "args": {"n": 1}, "call_id": "p1"},
                {"op": "request", "action": "ask_user", "args": {"n": 2}, "call_id": "p2"},
            ],
        )
        self.assertTrue(started.wait(5))
        receipts = self.receipts(proc, out, timeout=5)
        self.assertEqual([r["status"] for r in receipts], ["waiting", "waiting"])
        cancelled = job["service"].cancel_pending(reason="停止")
        self.assertEqual(len(cancelled), 2)
        for call_id in ("p1", "p2"):
            binding = _with_call(job["base"], call_id)
            self.assertEqual(job["service"].wait(call_id, binding, timeout=0.2)["status"], "cancelled")


class ReconnectTest(BridgeCase):
    def test_reconnect_after_server_restart_only_dispatches_once(self):
        started = threading.Event()
        calls = Counter()

        def handler(action, args, binding):
            calls[(action, binding["call_id"])] += 1
            started.set()
            return {"status": "waiting", "result": {"pending": True}, "error": None}

        job = self.job(handler)
        proc, out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q"}]},
                    "call_id": "reconnect-1",
                    "wait": 6,
                }
            ],
            retry=6,
        )
        self.assertTrue(started.wait(5))
        time.sleep(0.1)
        job["server"].stop()

        restarted_calls = Counter()

        def handler2(action, args, binding):
            restarted_calls[(action, binding["call_id"])] += 1
            return {"status": "waiting", "result": None, "error": None}

        restarted = control_bridge.ControlService(
            job["dir"], handler2, attempt_token=job["token"]
        )
        server2 = control_bridge.BridgeServer(
            job["dir"], restarted, job["identity"]
        ).start()
        self.addCleanup(server2.stop)
        restarted.set_connection(server2.connection)
        # Let the worker notice the new endpoint and reconnect.
        time.sleep(0.3)
        self.assertIsNone(proc.poll())
        self.assertEqual(restarted_calls[("ask_user", "reconnect-1")] + calls[("ask_user", "reconnect-1")], 1)
        binding = _with_call(job["base"], "reconnect-1")
        restarted.complete("reconnect-1", binding, result={"answers": ["after reconnect"]})
        receipt = self.receipts(proc, out, timeout=8)[0]
        self.assertIn(receipt["status"], ("duplicate", "ok"))
        self.assertEqual(receipt["result"], {"answers": ["after reconnect"]})
        self.assertEqual(calls[("ask_user", "reconnect-1")], 1)
        self.assertEqual(restarted_calls[("ask_user", "reconnect-1")], 0)

    def test_old_connection_and_old_attempt_cannot_affect_new_task(self):
        calls1 = Counter()

        def handler1(action, args, binding):
            calls1[(action, binding["call_id"])] += 1
            return {"root": "/old"}

        job = self.job(handler1, task="task-old", attempt="attempt-1")
        old_conn = RawConn(job["dir"])
        self.addCleanup(old_conn.close)
        handshake = old_conn.handshake
        old_base = handshake["binding"]

        # A replacement server on the same attempt invalidates old connections.
        def handler2(action, args, binding):
            calls1[("new-server", binding["call_id"])] += 1
            return {"root": "/new"}

        service2 = control_bridge.ControlService(
            job["dir"], handler2, attempt_token=job["token"]
        )
        server2 = control_bridge.BridgeServer(job["dir"], service2, job["identity"]).start()
        self.addCleanup(server2.stop)
        service2.set_connection(server2.connection)
        old_request = {
            "version": 1,
            "action": "get_workspace",
            "args": {},
            "binding": _with_call(old_base, "old-1"),
        }
        stale = old_conn.send(
            {
                "conn": handshake["connection"],
                "attempt": job["token"],
                "request": old_request,
                "wait_ms": 0,
            }
        )
        self.assertEqual(stale["status"], "error")
        self.assertIn(control_bridge.ERR_STALE_CONNECTION, stale["error"])
        self.assertEqual(calls1[("new-server", "old-1")], 0)
        # The old service also cannot complete calls after replacement.
        stale_complete = job["service"].complete(
            "old-1", _with_call(job["base"], "old-1"), result={"bad": True}
        )
        self.assertEqual(stale_complete["status"], "error")
        self.assertIn(control_bridge.ERR_STALE_CONNECTION, stale_complete["error"])

        # A brand-new connection that still presents the old connection token is stale.
        conn_new = RawConn(job["dir"])
        self.addCleanup(conn_new.close)
        new_handshake = conn_new.handshake
        stale2 = conn_new.send(
            {
                "conn": handshake["connection"],
                "attempt": job["token"],
                "request": {**old_request, "binding": _with_call(old_base, "old-2")},
                "wait_ms": 0,
            }
        )
        self.assertEqual(stale2["status"], "error")
        self.assertIn(control_bridge.ERR_STALE_CONNECTION, stale2["error"])
        # Stale connections are closed; a fresh connection with the new token works.
        conn_valid = RawConn(job["dir"])
        self.addCleanup(conn_valid.close)
        valid_handshake = conn_valid.handshake
        valid = conn_valid.send(
            {
                "conn": valid_handshake["connection"],
                "attempt": job["token"],
                "request": {**old_request, "binding": _with_call(old_base, "new-1")},
                "wait_ms": 0,
            }
        )
        self.assertEqual(valid["status"], "ok")
        self.assertEqual(valid["result"], {"root": "/new"})
        self.assertEqual(calls1[("new-server", "new-1")], 1)

        # A new attempt on the same task invalidates the old worker attempt token.
        identity2 = control_bridge.create_identity(
            job["dir"],
            _base_binding(task="task-old", attempt="attempt-2"),
        )
        calls2 = Counter()

        def handler3(action, args, binding):
            calls2[(action, binding["call_id"])] += 1
            return {"root": "/attempt-2"}

        service3 = control_bridge.ControlService(
            job["dir"], handler3, attempt_token=identity2["token"]
        )
        server3 = control_bridge.BridgeServer(job["dir"], service3, identity2).start()
        self.addCleanup(server3.stop)
        service3.set_connection(server3.connection)
        old_proc, old_out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "get_workspace",
                    "args": {},
                    "call_id": "old-attempt",
                }
            ],
            token=job["token"],
        )
        stale_attempt = self.receipts(old_proc, old_out)[0]
        self.assertEqual(stale_attempt["status"], "error")
        self.assertIn(control_bridge.ERR_STALE_ATTEMPT, stale_attempt["error"])
        self.assertEqual(calls2[("get_workspace", "old-attempt")], 0)
        new_proc, new_out = self.spawn(
            job["dir"],
            [
                {
                    "op": "request",
                    "action": "get_workspace",
                    "args": {},
                    "call_id": "new-attempt",
                }
            ],
            token=identity2["token"],
        )
        fresh = self.receipts(new_proc, new_out)[0]
        self.assertEqual(fresh["status"], "ok")
        self.assertEqual(fresh["result"], {"root": "/attempt-2"})
        self.assertEqual(calls2[("get_workspace", "new-attempt")], 1)


class FakeWorkerResourceTest(BridgeCase):
    def setUp(self):
        super().setUp()
        self.root = self.tmp / "app"
        (self.root / "Runs").mkdir(parents=True)
        self.runner = localrun.LocalRunner(self.root)
        self.jid = _id()
        self.sid = _id()
        self.stage = self.root / "Runs" / self.jid
        (self.stage / "base").mkdir(parents=True)

    def _command(self, stage):
        return [sys.executable, str(TEST_FILE), "--fake-worker", str(stage)]

    def _dispatch(self, requests, *, handler, final="ok"):
        self.runner.bind_control(handler, project_id="proj-local", role="worker")
        out = self.tmp / f"worker-{_id()}.json"
        options = {
            "provider": "codex",
            "mode": "edit",
            "model": "test-model",
            "control_identity": {"attempt_id": "attempt-local"},
            "bridge_test": {"out": str(out), "requests": requests, "retry": 6},
        }
        with mock.patch.object(localrun, "_worker_command", new=self._command):
            self.runner.dispatch(
                self.jid,
                self.sid,
                self.stage / "base",
                {"message": {"content": [{"type": "text", "text": "hello"}]}},
                options,
            )
        return out

    def _poll_terminal(self, jid=None, timeout=10.0):
        jid = jid or self.jid

        def terminal():
            state, offset, frames = self.runner.poll(jid, 0)
            if state not in ("starting", "running"):
                return state, frames
            return None

        return _wait_until(terminal, timeout=timeout)

    def test_dispatch_poll_api_continuation_cancel_and_cleanup(self):
        started = threading.Event()
        calls = []

        def handler(action, args, binding):
            calls.append((action, dict(args), dict(binding)))
            if action == "get_workspace":
                return {"root": "/workspace"}
            if action == "ask_user":
                started.set()
                return {"status": "waiting", "result": {"pending": True}, "error": None}
            return {"status": "error", "result": None, "error": "unknown"}

        requests = [
            {
                "op": "request",
                "action": "get_workspace",
                "args": {"n": 1},
                "call_id": "call-ws",
            },
            {
                "op": "request",
                "action": "ask_user",
                "args": {"questions": [{"id": "q1"}]},
                "call_id": "call-live",
                "wait": 5,
            },
            {
                "op": "request",
                "action": "ask_user",
                "args": {"questions": [{"id": "q2"}]},
                "call_id": "call-defer",
            },
        ]
        out = self._dispatch(requests, handler=handler)
        self.assertTrue(started.wait(6), "worker 的实时请求没有到达引擎。")
        time.sleep(0.15)
        # Engine polling must stay responsive while the bridge request waits.
        began = time.monotonic()
        state, offset, frames = self.runner.poll(self.jid, 0)
        self.assertLess(time.monotonic() - began, 1.0)
        self.assertIn(state, ("starting", "running"))
        identity = control_bridge.read_identity(self.stage / ".local" / "control")
        base = {field: identity[field] for field in BASE_FIELDS}
        self.assertEqual(base["project_id"], "proj-local")
        self.assertEqual(base["attempt_id"], "attempt-local")
        # Shared API/remote entry while the worker is waiting.
        api_binding = _with_call(base, "api-ws")
        api = self.runner.handle("get_workspace", {"from": "api"}, api_binding)
        self.assertEqual(api["status"], "ok")
        self.assertEqual(api["result"], {"root": "/workspace"})
        # Wrong attempt identity must be rejected by the same entry point.
        wrong = self.runner.handle(
            "get_workspace", {}, {**base, "attempt_id": "other", "call_id": "bad"}
        )
        self.assertEqual(wrong["status"], "error")
        self.assertIn("身份绑定", wrong["error"])
        # Live completion wakes the waiting worker.
        done = self.runner.complete(
            "call-live",
            {"answers": [{"id": "q1", "value": "ok"}]},
            binding=_with_call(base, "call-live"),
        )
        self.assertEqual(done["status"], "ok")
        state, frames = self._poll_terminal()
        self.assertEqual(state, "ok")
        worker = json.loads(out.read_text(encoding="utf-8"))
        receipts = worker["receipts"]
        self.assertEqual(receipts[0]["status"], "ok")
        self.assertEqual(receipts[1]["status"], "ok")
        self.assertEqual(receipts[1]["result"], {"answers": [{"id": "q1", "value": "ok"}]})
        self.assertEqual(receipts[2]["status"], "waiting")
        self.assertEqual(
            Path(worker["env"]["dir"]).resolve(), (self.stage / ".local" / "control").resolve()
        )
        self.assertTrue(worker["env"]["token"])
        # The worker binding is engine-bound and call ids are per invocation.
        ws_call = next(item for item in calls if item[2]["call_id"] == "call-ws")
        self.assertEqual(ws_call[2]["task_id"], self.jid)
        self.assertEqual(ws_call[2]["session_id"], self.sid)
        self.assertEqual(ws_call[2]["project_id"], "proj-local")
        self.assertEqual(ws_call[2]["attempt_id"], "attempt-local")
        self.assertEqual(ws_call[2]["role"], "worker")
        self.assertEqual(
            sum(1 for item in calls if item[0] == "ask_user" and item[2]["call_id"] == "call-live"),
            1,
        )
        # Server resources were released on terminal poll.
        self.assertNotIn(self.jid, self.runner._control_bridges)
        self.assertIsNone(control_bridge.read_endpoint(self.stage / ".local" / "control"))
        # 结束后接续：the pending receipt survives the worker/server and is completed later.
        defer_binding = _with_call(base, "call-defer")
        late = self.runner.complete("call-defer", {"answers": ["later"]}, binding=defer_binding)
        self.assertEqual(late["status"], "ok")
        waited = self.runner.wait_for("call-defer", defer_binding, timeout=0.5)
        self.assertEqual(waited["status"], "ok")
        self.assertEqual(waited["result"], {"answers": ["later"]})
        duplicate = self.runner.handle(
            "ask_user",
            {"questions": [{"id": "q2"}]},
            defer_binding,
        )
        self.assertEqual(duplicate["status"], "duplicate")
        self.assertEqual(duplicate["result"], {"answers": ["later"]})
        # Cleanup frees the job workspace and any bridge state.
        self.runner.cleanup(self.jid)
        self.assertFalse((self.stage / ".local").exists())

    def test_cancel_while_waiting_and_resource_release(self):
        started = threading.Event()

        def handler(action, args, binding):
            if action == "ask_user":
                started.set()
                return {"status": "waiting", "result": {"pending": True}, "error": None}
            return {"root": "/w"}

        out = self._dispatch(
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q"}]},
                    "call_id": "call-cancel",
                    "wait": 10,
                }
            ],
            handler=handler,
        )
        self.assertTrue(started.wait(6))
        time.sleep(0.15)
        state = self.runner.cancel(self.jid)
        self.assertEqual(state, "cancelled")
        worker = json.loads(self.wait_file(out, timeout=8).read_text(encoding="utf-8"))
        receipt = worker["receipts"][0]
        self.assertEqual(receipt["status"], "cancelled")
        self.assertIn("停止", receipt["error"])
        final_state, _ = self._poll_terminal()
        self.assertEqual(final_state, "cancelled")
        self.assertNotIn(self.jid, self.runner._control_bridges)
        self.runner.cleanup(self.jid)
        self.assertFalse((self.stage / ".local").exists())
        leftovers = [
            thread
            for thread in threading.enumerate()
            if thread.name.startswith("liny-control") and thread.is_alive()
        ]
        self.assertEqual(leftovers, [])
        # No leaked descriptors from the bridge listener/connections.
        import resource

        soft, _ = resource.getrlimit(resource.RLIMIT_NOFILE)
        self.assertGreater(soft, 0)

    def test_new_localrunner_poll_reopens_bridge_for_restart(self):
        started = threading.Event()

        def handler(action, args, binding):
            if action == "ask_user":
                started.set()
                return {"status": "waiting", "result": {"pending": True}, "error": None}
            return {"root": "/w"}

        out = self._dispatch(
            [
                {
                    "op": "request",
                    "action": "ask_user",
                    "args": {"questions": [{"id": "q"}]},
                    "call_id": "restart-1",
                    "wait": 6,
                }
            ],
            handler=handler,
        )
        self.assertTrue(started.wait(6))
        time.sleep(0.15)
        # Simulate the engine process disappearing: its bridge stops abruptly.
        self.runner._close_bridge(self.jid)
        time.sleep(0.2)
        # A new LocalRunner on the same root reopens the bridge while polling.
        restarted = localrun.LocalRunner(self.root)
        restarted.bind_control(handler, project_id="proj-local", role="worker")
        state, _, _ = restarted.poll(self.jid, 0)
        self.assertIn(state, ("starting", "running"))
        identity = control_bridge.read_identity(self.stage / ".local" / "control")
        base = {field: identity[field] for field in BASE_FIELDS}
        own = restarted._control_bridges.get(self.jid)
        self.assertIsNotNone(own)
        self.assertIsNotNone(control_bridge.read_endpoint(self.stage / ".local" / "control"))
        # The worker reconnects and receives the later completion exactly once.
        time.sleep(0.25)
        done = restarted.complete(
            "restart-1",
            {"answers": ["reconnected"]},
            binding=_with_call(base, "restart-1"),
        )
        self.assertEqual(done["status"], "ok")
        worker = json.loads(self.wait_file(out, timeout=8).read_text(encoding="utf-8"))
        receipt = worker["receipts"][0]
        self.assertIn(receipt["status"], ("duplicate", "ok"))
        self.assertEqual(receipt["result"], {"answers": ["reconnected"]})
        # Finish and clean up both runners.
        restarted.poll(self.jid, 0)
        _wait_until(
            lambda: restarted.poll(self.jid, 0)[0] not in ("starting", "running"),
            timeout=8,
        )
        restarted.cleanup(self.jid)
        self.runner._close_bridge(self.jid)
        self.assertNotIn(self.jid, restarted._control_bridges)


def _client_raw(control_dir: Path, item: dict, client) -> dict:
    endpoint = control_bridge.read_endpoint(Path(control_dir))
    if endpoint is None:
        raise AssertionError("没有可用的控制桥端点。")
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(5.0)
    sock.connect(endpoint["path"])
    file = sock.makefile("rwb", buffering=0)
    try:
        handshake = json.loads(file.readline())
        binding = {**handshake["binding"], "call_id": item.get("call_id", "raw")}
        binding.update(item.get("binding_override", {}))
        request = {
            "version": item.get("version", 1),
            "action": item.get("action", "get_workspace"),
            "args": item.get("args", {}),
        }
        if not item.get("omit_binding"):
            request["binding"] = binding
        envelope = {
            "conn": item.get("conn", handshake["connection"]),
            "attempt": item.get("attempt", client.attempt_token),
            "request": request,
            "wait_ms": item.get("wait_ms", 0),
        }
        file.write(json.dumps(envelope, ensure_ascii=False).encode("utf-8") + b"\n")
        line = file.readline()
        if not line:
            return {"status": "error", "call_id": "", "result": None, "error": "连接已关闭"}
        return json.loads(line)
    finally:
        with contextlib.suppress(OSError):
            file.close()
        with contextlib.suppress(OSError):
            sock.close()


def _execute_requests(client, requests):
    results = []
    for item in requests:
        op = item.get("op", "request")
        if op == "request":
            results.append(
                client.request(
                    item["action"],
                    item.get("args", {}),
                    call_id=item.get("call_id"),
                    wait=item.get("wait"),
                )
            )
        elif op == "resume":
            results.append(
                client.resume(
                    item["call_id"],
                    action=item.get("action"),
                    args=item.get("args"),
                    wait=item.get("wait"),
                )
            )
        elif op == "cancel":
            results.append(client.cancel(item["call_id"], reason=item.get("reason")))
        else:
            raise AssertionError(f"未知客户端操作: {op}")
    return results


def _client_main(cfg_path: Path):
    cfg = json.loads(Path(cfg_path).read_text(encoding="utf-8"))
    control_dir = Path(cfg["control_dir"])
    client = control_bridge.WorkerClient(
        control_dir,
        attempt_token=cfg.get("attempt_token"),
        retry=cfg.get("retry", 5.0),
    )
    results = []
    try:
        for item in cfg["requests"]:
            if item.get("op") == "raw":
                results.append(_client_raw(control_dir, item, client))
            else:
                results.extend(_execute_requests(client, [item]))
    finally:
        client.close()
    _atomic_write(
        Path(cfg["out"]),
        {"receipts": results, "pid": os.getpid()},
    )


def _fake_worker_main(stage_arg: str):
    stage = Path(stage_arg)
    work = stage / ".local"
    rec = localrun._record(work)
    rec["state"] = "running"
    localrun._save(stage / ".local.json", rec)
    control_bridge.export_environment(work / "control")
    request = json.loads((work / "request").read_text(encoding="utf-8"))
    cfg = request["options"]["bridge_test"]
    out = Path(cfg["out"])
    try:
        client = control_bridge.WorkerClient.from_env(retry=cfg.get("retry", 6))
        try:
            receipts = _execute_requests(client, cfg["requests"])
        finally:
            client.close()
        _atomic_write(
            out,
            {
                "receipts": receipts,
                "env": {
                    "dir": os.environ.get(control_bridge.ENV_DIR),
                    "token": os.environ.get(control_bridge.ENV_TOKEN),
                },
            },
        )
        localrun._finish(
            work,
            rec,
            "ok",
            {"type": "result", "subtype": "success", "result": "done", "is_error": False},
        )
    except BaseException:
        _atomic_write(out, {"error": traceback.format_exc()})
        localrun._finish(work, rec, "interrupted", localrun._error("测试 worker 失败。"))
        raise


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--client":
        _client_main(Path(sys.argv[2]))
    elif len(sys.argv) >= 3 and sys.argv[1] == "--fake-worker":
        _fake_worker_main(sys.argv[2])
    else:
        unittest.main()
