"""Exercise SSH startup and teardown without a network connection or real accounts."""

import json
import os
import shutil
import socket
import sys
import tempfile
import threading
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_tunnel
import transport

FAKE_SSH = r"""
import json, sys, time
from pathlib import Path
home = Path(__file__).parent
with open(home / "calls", "a") as f:
    print(json.dumps(sys.argv[1:]), file=f)
mode = (home / "mode").read_text()
if mode == "offline":
    print("ready", file=sys.stderr)
    print("connection reset MOCK_PRIVATE_TEXT", file=sys.stderr)
    sys.exit(255)
if mode in ("denied", "stale"):
    if mode == "stale":
        (home / "mode").write_text("ready")
    print("remote port forwarding failed MOCK_PRIVATE_TEXT", file=sys.stderr)
    sys.exit(255)
print("banner\nrea", end="", flush=True)
if mode == "partial":
    time.sleep(10)
time.sleep(0.01)
print("dy", flush=True)
if mode == "stuck":
    time.sleep(10)
sys.stdin.buffer.read()
"""


class TunnelTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="liny test ")
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name)
        ssh = self.path / "ssh"
        ssh.write_text("#!" + sys.executable + "\n" + FAKE_SSH)
        ssh.chmod(0o700)
        self.mode = self.path / "mode"
        self.mode.write_text("ready")
        self.states = []
        self.transport = SimpleNamespace(
            _id=transport._id,
            _HOST="fixture@local",
            _SSH=[
                str(ssh),
                "-T",
                "-o",
                "StrictHostKeyChecking=yes",
                "-o",
                "ClearAllForwardings=yes",
                "-oControlMaster=auto",
                "-o",
                "ControlPath=existing",
                "-o",
                "ControlPersist=90",
                "-i",
                "/fake/identity",
            ],
            _state=self.state,
            Offline=transport.Offline,
        )
        self.jid = uuid.uuid4().hex
        self.local = str(self.path / "client.sock")
        self.tunnel = mcp_tunnel.Tunnel(self.transport, self.jid, self.local)
        self.addCleanup(self.tunnel.close)

    def state(self, op, jid):
        self.states.append((op, jid))
        return {"mcp_prepare": "ready", "mcp_cleanup": "removed"}[op]

    def calls(self):
        return [
            json.loads(line) for line in (self.path / "calls").read_text().splitlines()
        ]

    def test_dedicated_forward_idempotent_setup_and_close(self):
        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(lambda _: self.tunnel.ensure(), range(4)))
        [argv] = self.calls()
        remote = f"/tmp/liny-{self.jid}/mcp.sock"
        self.assertEqual(argv[argv.index("-R") + 1], f"{remote}:{self.local}")
        self.assertEqual(argv[-2], self.transport._HOST)
        self.assertIn(f"test -S {remote} && echo ready", argv[-1])
        self.assertNotIn(self.local, argv[-1])
        self.assertIn("StrictHostKeyChecking=yes", argv)
        self.assertIn("/fake/identity", argv)
        self.assertIn("ExitOnForwardFailure=yes", argv)
        self.assertIn("ControlMaster=no", argv)
        self.assertIn("ControlPath=none", argv)
        self.assertIn("ControlPersist=no", argv)
        self.assertNotIn("ClearAllForwardings", " ".join(argv))
        self.assertNotIn("ControlMaster=auto", " ".join(argv))
        self.assertNotIn("ControlPath=existing", argv)
        self.assertIn("ClearAllForwardings=yes", self.transport._SSH)
        self.assertEqual(self.states, [("mcp_prepare", self.jid)])
        proc = self.tunnel._proc
        self.tunnel.close()
        self.tunnel.close()
        self.assertEqual(proc.poll(), 0)
        self.assertEqual(
            self.states, [("mcp_prepare", self.jid), ("mcp_cleanup", self.jid)]
        )

    def test_reconnect_after_client_dies(self):
        self.tunnel.ensure()
        proc = self.tunnel._proc
        proc.kill()
        proc.wait(timeout=1)
        self.tunnel.ensure()
        first, second = self.calls()
        self.assertEqual(first, second)
        self.assertIsNone(self.tunnel._proc.poll())
        self.assertEqual(
            [op for op, _ in self.states], ["mcp_prepare", "mcp_cleanup", "mcp_prepare"]
        )

    def test_offline_retries_and_no_stderr_as_handshake(self):
        self.mode.write_text("offline")
        with self.assertRaises(transport.Offline) as ex:
            self.tunnel.ensure()
        self.assertNotIn("MOCK_PRIVATE_TEXT", str(ex.exception))
        self.mode.write_text("ready")
        self.tunnel.ensure()
        self.assertEqual(len(self.calls()), 2)

    def test_rejected_forward_is_reported_without_diagnostics(self):
        self.mode.write_text("denied")
        with self.assertRaisesRegex(RuntimeError, "SSH 转发") as ex:
            self.tunnel.ensure()
        self.assertNotIn("MOCK_PRIVATE_TEXT", str(ex.exception))
        self.tunnel.close()
        self.assertEqual(self.states[-1], ("mcp_cleanup", self.jid))

    def test_stale_socket_from_previous_app_session(self):
        self.mode.write_text("stale")
        self.tunnel.ensure()
        first, second = self.calls()
        self.assertEqual(first, second)
        self.assertEqual(
            [op for op, _ in self.states], ["mcp_prepare", "mcp_cleanup", "mcp_prepare"]
        )

    def test_close_during_preparation_cannot_launch_a_late_client(self):
        started, release = threading.Event(), threading.Event()

        def prepare(op, jid):
            if op == "mcp_prepare":
                started.set()
                release.wait(3)
            return self.state(op, jid)

        self.transport._state = prepare
        with ThreadPoolExecutor(max_workers=2) as pool:
            ensure = pool.submit(self.tunnel.ensure)
            self.assertTrue(started.wait(1))
            close = pool.submit(self.tunnel.close)
            self.assertTrue(self.tunnel._closed.wait(1))
            release.set()
            close.result(timeout=2)
            with self.assertRaises(RuntimeError):
                ensure.result(timeout=2)
        self.assertFalse((self.path / "calls").exists())
        self.assertEqual(self.states[-1], ("mcp_cleanup", self.jid))

    def test_partial_output_cannot_stall_startup(self):
        self.mode.write_text("partial")
        with patch.object(mcp_tunnel, "_START_TIMEOUT", 0.3):
            start = time.monotonic()
            with self.assertRaises(transport.Offline):
                self.tunnel.ensure()
            self.assertLess(time.monotonic() - start, 2)
        self.assertIsNone(self.tunnel._proc)

    def test_close_reaps_stuck_process_and_bounds_offline_cleanup(self):
        self.mode.write_text("stuck")
        self.tunnel.ensure()
        proc = self.tunnel._proc
        release = threading.Event()
        self.addCleanup(release.set)

        def slow_cleanup(op, jid):
            self.state(op, jid)
            release.wait(5)
            raise transport.Offline()

        self.transport._state = slow_cleanup
        start = time.monotonic()
        self.tunnel.close()
        self.assertLess(time.monotonic() - start, 2)
        self.assertIsNotNone(proc.poll())
        self.assertEqual(self.states[-1], ("mcp_cleanup", self.jid))

    def test_invalid_id_and_paths_fail_before_preparation(self):
        for jid, local in [
            (self.jid + ";", self.local),
            (self.jid, "relative"),
            (self.jid, "/path:123"),
            (self.jid, "/path\n"),
        ]:
            with self.subTest(jid=jid, local=local), self.assertRaises(ValueError):
                mcp_tunnel.Tunnel(self.transport, jid, local)
        self.assertEqual(self.states, [])

    def test_only_explicit_agent_opt_in_is_sent(self):
        user = {"type": "user", "message": {"role": "user", "content": "test"}}
        for mode in ("ask", "edit", "agent"):
            for enabled in (True, False, 1, "true", None):
                options = {"mode": mode, "mcp": enabled, "local_path": self.local}
                conf, body = map(
                    json.loads, transport._payload(self.jid, user, options).splitlines()
                )
                self.assertEqual(body, user)
                self.assertNotIn("local_path", conf)
                if mode == "agent" and enabled is True:
                    self.assertIs(conf["mcp"], True)
                else:
                    self.assertNotIn("mcp", conf)


class FakeControlBridge:
    """In-memory control bridge test double supporting sync, waiting, and cancel."""

    def __init__(self):
        self.lock = threading.Lock()
        self.calls = []
        self.cancelled = []
        self.behaviors = {}

    def set_behavior(self, action, handler):
        with self.lock:
            self.behaviors[action] = handler

    def handle(self, action, args, binding):
        with self.lock:
            self.calls.append((action, args, dict(binding)))
            handler = self.behaviors.get(action)
        if handler is not None:
            return handler(action, args, binding)
        return {
            "status": "ok",
            "call_id": binding["call_id"],
            "result": {"echo": action, "args": args, "binding": dict(binding)},
            "error": None,
        }

    def cancel(self, binding):
        with self.lock:
            self.cancelled.append(dict(binding))
            handler = self.behaviors.get("__cancel__")
        if handler is not None:
            handler(binding)


class SimulatedTunnelProxy:
    """Local AF_UNIX stream proxy simulating an SSH -R tunnel with fault injection."""

    def __init__(self, target_socket: str):
        self._dir = tempfile.TemporaryDirectory(prefix="lyp-", dir="/tmp")
        self.public_path = os.path.join(self._dir.name, "r.sock")
        self._lock = threading.Lock()
        self._target = target_socket
        self._closed = False
        self._pairs: list[tuple[socket.socket, socket.socket]] = []
        self._threads: list[threading.Thread] = []
        self._listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._listener.bind(self.public_path)
        self._listener.listen(8)
        self._listener.settimeout(0.1)
        self._accept_thread = threading.Thread(target=self._accept, daemon=True)
        self._accept_thread.start()

    def _accept(self):
        while True:
            with self._lock:
                if self._closed:
                    return
            try:
                client, _ = self._listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            with self._lock:
                if self._closed:
                    client.close()
                    return
                target = self._target
            upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                upstream.connect(target)
            except OSError:
                upstream.close()
                client.close()
                continue
            pair = (client, upstream)
            with self._lock:
                self._pairs.append(pair)
            t1 = threading.Thread(
                target=self._pipe, args=(client, upstream), daemon=True
            )
            t2 = threading.Thread(
                target=self._pipe, args=(upstream, client), daemon=True
            )
            with self._lock:
                self._threads.extend((t1, t2))
            t1.start()
            t2.start()

    @staticmethod
    def _pipe(src: socket.socket, dst: socket.socket):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except OSError:
            pass
        finally:
            with suppress(OSError):
                dst.shutdown(socket.SHUT_RDWR)
            with suppress(OSError):
                dst.close()
            with suppress(OSError):
                src.close()

    def drop_connections(self, *, partial_to_client: bytes = b"") -> None:
        with self._lock:
            pairs = list(self._pairs)
            self._pairs.clear()
        for client, upstream in pairs:
            if partial_to_client:
                with suppress(OSError):
                    client.sendall(partial_to_client)
            for sock in (client, upstream):
                with suppress(OSError):
                    sock.shutdown(socket.SHUT_RDWR)
                with suppress(OSError):
                    sock.close()

    def replace_target(self, target_socket: str) -> None:
        with self._lock:
            self._target = target_socket
        self.drop_connections()

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            threads = list(self._threads)
        self.drop_connections()
        with suppress(OSError):
            self._listener.close()
        self._accept_thread.join(timeout=1.0)
        for thread in threads:
            thread.join(timeout=0.5)
        self._dir.cleanup()


class ExtendedTunnelTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="lyt-", dir="/tmp")
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name)
        ssh = self.path / "ssh"
        ssh.write_text("#!" + sys.executable + "\n" + FAKE_SSH)
        ssh.chmod(0o700)
        self.mode = self.path / "mode"
        self.mode.write_text("ready")
        self.states = []
        self.transport = SimpleNamespace(
            _id=transport._id,
            _HOST="fixture@local",
            _SSH=[
                str(ssh),
                "-T",
                "-o",
                "StrictHostKeyChecking=yes",
                "-o",
                "ClearAllForwardings=yes",
                "-oControlMaster=auto",
            ],
            _state=self.state,
            Offline=transport.Offline,
        )
        self.jid = uuid.uuid4().hex

    def state(self, op, jid):
        self.states.append((op, jid))
        return {"mcp_prepare": "ready", "mcp_cleanup": "removed"}[op]

    def calls(self):
        return [
            json.loads(line) for line in (self.path / "calls").read_text().splitlines()
        ]

    def test_dual_channel_ssh_forward_and_reconnect_replacement(self):
        desktop = str(self.path / "desktop.sock")
        control = str(self.path / "control.sock")
        tunnel = mcp_tunnel.Tunnel(
            self.transport, self.jid, desktop, control_socket=control
        )
        self.addCleanup(tunnel.close)
        tunnel.ensure()
        self.assertEqual(tunnel.generation, 1)
        self.assertTrue(tunnel.active)
        self.assertEqual(tunnel.remote_socket, f"/tmp/liny-{self.jid}/mcp.sock")
        self.assertEqual(
            tunnel.control_remote_socket, f"/tmp/liny-{self.jid}/control.sock"
        )
        [first_argv] = self.calls()
        r_flags = [
            first_argv[i + 1]
            for i, arg in enumerate(first_argv)
            if arg == "-R"
        ]
        self.assertEqual(
            r_flags,
            [
                f"/tmp/liny-{self.jid}/mcp.sock:{desktop}",
                f"/tmp/liny-{self.jid}/control.sock:{control}",
            ],
        )
        self.assertIn(
            f"test -S /tmp/liny-{self.jid}/mcp.sock && "
            f"test -S /tmp/liny-{self.jid}/control.sock && echo ready",
            first_argv[-1],
        )

        old_proc = tunnel._proc
        gen = tunnel.reconnect()
        self.assertEqual(gen, 2)
        self.assertIsNotNone(old_proc.poll())
        self.assertIsNot(tunnel._proc, old_proc)
        self.assertIsNone(tunnel._proc.poll())

        new_control = str(self.path / "control-v2.sock")
        gen = tunnel.replace_sockets(control_socket=new_control)
        self.assertEqual(gen, 3)
        third_argv = self.calls()[-1]
        self.assertIn(f"/tmp/liny-{self.jid}/control.sock:{new_control}", third_argv)

    def test_control_only_ssh_forward_without_desktop_mcp(self):
        control = str(self.path / "control.sock")
        tunnel = mcp_tunnel.Tunnel(self.transport, self.jid, control_socket=control)
        self.addCleanup(tunnel.close)
        tunnel.ensure()
        [argv] = self.calls()
        self.assertIsNone(tunnel.remote_socket)
        self.assertEqual(
            tunnel.control_remote_socket, f"/tmp/liny-{self.jid}/control.sock"
        )
        self.assertEqual(
            argv[argv.index("-R") + 1],
            f"/tmp/liny-{self.jid}/control.sock:{control}",
        )
        self.assertNotIn("mcp.sock", " ".join(argv))
        self.assertIn(
            f"test -S /tmp/liny-{self.jid}/control.sock && echo ready", argv[-1]
        )

    def test_local_dual_and_control_only_socket_links_and_cleanup(self):
        remote_dir = Path(f"/tmp/liny-{self.jid}")
        self.addCleanup(lambda: shutil.rmtree(remote_dir, ignore_errors=True))

        def local_state(op, jid):
            self.states.append((op, jid))
            d = Path(f"/tmp/liny-{jid}")
            if op == "mcp_prepare":
                d.mkdir(mode=0o700, exist_ok=True)
                return "ready"
            if op == "mcp_cleanup":
                if d.exists():
                    mcp_sock = d / "mcp.sock"
                    if mcp_sock.exists():
                        mcp_sock.unlink()
                    d.rmdir()
                return "removed"
            raise AssertionError(op)

        local_transport = SimpleNamespace(
            _id=transport._id,
            local=True,
            _state=local_state,
            Offline=transport.Offline,
        )
        desktop_path = str(self.path / "d.sock")
        control_path = str(self.path / "c.sock")
        desktop_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        control_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(desktop_srv.close)
        self.addCleanup(control_srv.close)
        desktop_srv.bind(desktop_path)
        desktop_srv.listen(2)
        control_srv.bind(control_path)
        control_srv.listen(2)

        tunnel = mcp_tunnel.Tunnel(
            local_transport, self.jid, desktop_path, control_socket=control_path
        )
        self.addCleanup(tunnel.close)
        tunnel.ensure()
        tunnel.ensure()  # idempotent when inodes match
        self.assertEqual(tunnel.generation, 1)
        self.assertTrue((remote_dir / "mcp.sock").is_socket())
        self.assertTrue((remote_dir / "control.sock").is_socket())

        # Replace the control socket inode and verify ensure() refreshes the link.
        control_srv.close()
        os.unlink(control_path)
        control_srv2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(control_srv2.close)
        control_srv2.bind(control_path)
        control_srv2.listen(2)
        tunnel.ensure()
        self.assertEqual(tunnel.generation, 2)
        self.assertTrue(
            os.path.samestat(
                os.lstat(control_path), os.lstat(remote_dir / "control.sock")
            )
        )
        tunnel.close()
        self.assertFalse(remote_dir.exists())

    def test_extended_tunnel_validation(self):
        valid = str(self.path / "ok.sock")
        with self.assertRaises(ValueError):
            mcp_tunnel.Tunnel(self.transport, self.jid)
        with self.assertRaises(ValueError):
            mcp_tunnel.Tunnel(self.transport, self.jid, valid, control_socket=valid)
        with self.assertRaises(ValueError):
            mcp_tunnel.Tunnel(
                self.transport,
                self.jid,
                valid,
                control_socket=str(self.path / "c.sock"),
                control_remote_name="mcp.sock",
            )
        for bad_name in ("", "../control.sock", "a/b.sock", "bad name"):
            with self.subTest(bad_name=bad_name), self.assertRaises(ValueError):
                mcp_tunnel.Tunnel(
                    self.transport,
                    self.jid,
                    control_socket=valid,
                    control_remote_name=bad_name,
                )
        with self.assertRaises(ValueError):
            mcp_tunnel.Tunnel(
                self.transport, self.jid, control_socket="relative/control.sock"
            )


class ControlTunnelTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="lyct-", dir="/tmp")
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name)
        ssh = self.path / "ssh"
        ssh.write_text("#!" + sys.executable + "\n" + FAKE_SSH)
        ssh.chmod(0o700)
        (self.path / "mode").write_text("ready")
        self.states = []
        self.ssh_transport = SimpleNamespace(
            _id=transport._id,
            _HOST="fixture@local",
            _SSH=[str(ssh), "-T", "-o", "StrictHostKeyChecking=yes"],
            _state=self.state,
            Offline=transport.Offline,
        )

    def state(self, op, jid):
        self.states.append((op, jid))
        return {"mcp_prepare": "ready", "mcp_cleanup": "removed"}[op]

    def make_binding(
        self,
        *,
        session_id="sess-1",
        task_id="task-1",
        attempt_id="attempt-1",
        project_id="proj-1",
        role="worker",
    ):
        return mcp_tunnel.ControlBinding(
            session_id=session_id,
            task_id=task_id,
            attempt_id=attempt_id,
            project_id=project_id,
            role=role,
        )

    def make_control_tunnel(self, binding=None, bridge=None, desktop_socket=None):
        jid = uuid.uuid4().hex
        b = binding or self.make_binding(task_id=jid)
        br = bridge or FakeControlBridge()
        ct = mcp_tunnel.ControlTunnel(
            self.ssh_transport,
            jid,
            binding=b,
            bridge=br,
            desktop_socket=desktop_socket,
        )
        self.addCleanup(ct.close)
        ct.ensure()
        proxy = SimulatedTunnelProxy(ct.local_control_socket)
        self.addCleanup(proxy.close)
        return ct, proxy, br

    def test_identity_binding_and_spoofing_rejection(self):
        binding = self.make_binding(
            session_id="s-alpha",
            task_id="t-alpha",
            attempt_id="a-1",
            project_id="p-alpha",
            role="host",
        )
        ct, proxy, bridge = self.make_control_tunnel(binding=binding)
        # Client omits identity fields; engine binding must supply all of them.
        with mcp_tunnel.ControlClient(proxy.public_path) as client:
            receipt = client.request(
                "get_workspace", {"detail": "summary"}, call_id="c-bind-1"
            )
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual(receipt["call_id"], "c-bind-1")
            self.assertEqual(receipt["session_id"], "s-alpha")
            self.assertEqual(receipt["task_id"], "t-alpha")
            self.assertEqual(receipt["attempt_id"], "a-1")
            self.assertIsNone(receipt["error"])
            self.assertEqual(
                receipt["result"]["binding"],
                {
                    "project_id": "p-alpha",
                    "session_id": "s-alpha",
                    "task_id": "t-alpha",
                    "attempt_id": "a-1",
                    "call_id": "c-bind-1",
                    "role": "host",
                },
            )

            # Attempt to spoof session_id, task_id, attempt_id, project_id, role.
            for idx, bad_fields in enumerate(
                (
                    {"session_id": "s-other"},
                    {"task_id": "t-other"},
                    {"attempt_id": "a-2"},
                    {"project_id": "p-other"},
                    {"role": "admin"},
                    {"binding": {"attempt_id": "a-forged"}},
                )
            ):
                cid = f"c-spoof-{idx}"
                client.send_request(
                    "submit_plan", {"tasks": []}, call_id=cid, extra=bad_fields
                )
                err = client.wait_receipt(cid)
                self.assertEqual(err["status"], "error")
                self.assertEqual(err["error"]["code"], "identity_mismatch")

            # Unknown protocol version and malformed payloads never reach bridge.
            for bad_ver in (0, 2, "1", True):
                cid = f"c-ver-{bad_ver}"
                client.send_raw(
                    {
                        "version": bad_ver,
                        "type": "request",
                        "call_id": cid,
                        "action": "task_status",
                        "args": {},
                    }
                )
                err = client.wait_receipt(cid)
                self.assertEqual(err["status"], "error")
                self.assertEqual(err["error"]["code"], "unsupported_version")

            client.send_raw(
                {
                    "version": 1,
                    "type": "request",
                    "call_id": "c-bad-args",
                    "action": "task_status",
                    "args": ["not-a-dict"],
                }
            )
            err = client.wait_receipt("c-bad-args")
            self.assertEqual(err["status"], "error")
            self.assertEqual(err["error"]["code"], "invalid_request")

        self.assertEqual(len(bridge.calls), 1)
        self.assertEqual(bridge.calls[0][2]["call_id"], "c-bind-1")

    def test_concurrent_isolation_across_sessions_tasks_and_attempts(self):
        configs = [
            self.make_binding(
                session_id="sess-A", task_id="task-1", attempt_id="att-1", role="host"
            ),
            self.make_binding(
                session_id="sess-A", task_id="task-2", attempt_id="att-1", role="worker"
            ),
            self.make_binding(
                session_id="sess-A", task_id="task-2", attempt_id="att-2", role="worker"
            ),
            self.make_binding(
                session_id="sess-B", task_id="task-1", attempt_id="att-1", role="planner"
            ),
        ]
        instances = [self.make_control_tunnel(binding=cfg) for cfg in configs]

        def exercise(idx):
            ct, proxy, bridge = instances[idx]
            cfg = configs[idx]
            with mcp_tunnel.ControlClient(proxy.public_path, binding=cfg) as client:
                # Same call_id across all 4 concurrent tunnels must stay isolated.
                r1 = client.request(
                    "send_message",
                    {"idx": idx, "tag": f"{cfg.session_id}/{cfg.task_id}/{cfg.attempt_id}"},
                    call_id="shared-call-id",
                )
                r2 = client.request("task_status", {"idx": idx}, call_id="status-1")
                return r1, r2

        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(exercise, range(4)))

        for idx, (r1, r2) in enumerate(results):
            cfg = configs[idx]
            bridge = instances[idx][2]
            self.assertEqual(r1["status"], "ok")
            self.assertEqual(r1["result"]["args"]["idx"], idx)
            self.assertEqual(r1["result"]["binding"]["session_id"], cfg.session_id)
            self.assertEqual(r1["result"]["binding"]["task_id"], cfg.task_id)
            self.assertEqual(r1["result"]["binding"]["attempt_id"], cfg.attempt_id)
            self.assertEqual(r1["result"]["binding"]["role"], cfg.role)
            self.assertEqual(r2["status"], "ok")
            self.assertEqual(len(bridge.calls), 2)

        # Cancelling tunnel 0 must not impact tunnels 1..3.
        instances[0][0].cancel(reason="stop_one")
        with mcp_tunnel.ControlClient(instances[0][1].public_path) as c0:
            cancelled = c0.request("task_status", {}, call_id="after-cancel")
            self.assertEqual(cancelled["status"], "cancelled")
        with mcp_tunnel.ControlClient(instances[1][1].public_path) as c1:
            alive = c1.request("task_status", {}, call_id="still-alive")
            self.assertEqual(alive["status"], "ok")

    def test_disconnect_reconnect_and_receipt_replay_after_completion(self):
        started = threading.Event()
        release = threading.Event()
        bridge = FakeControlBridge()

        def slow_ask(action, args, binding):
            started.set()
            release.wait(3.0)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"answers": {"q1": "选项A"}},
                "error": None,
            }

        bridge.set_behavior("ask_user", slow_ask)
        ct, proxy, _ = self.make_control_tunnel(bridge=bridge)

        client1 = mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0)
        self.addCleanup(client1.close)
        client1.connect()
        client1.send_request(
            "ask_user", {"questions": [{"id": "q1"}]}, call_id="call-replay-1"
        )
        self.assertTrue(started.wait(2.0))

        # Drop the simulated tunnel with a truncated partial frame before reply.
        proxy.drop_connections(
            partial_to_client=b'{"version":1,"type":"receipt","status":"o'
        )
        with self.assertRaises(ConnectionError):
            client1.wait_receipt("call-replay-1", timeout=2.0)

        # Let the bridge complete while no remote peer is connected.
        release.set()
        time.sleep(0.05)

        # Reconnect and resend the same call_id + args: replay original receipt.
        with mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0) as client2:
            replayed = client2.request(
                "ask_user", {"questions": [{"id": "q1"}]}, call_id="call-replay-1"
            )
            self.assertEqual(replayed["status"], "ok")
            self.assertTrue(replayed["replayed"])
            self.assertEqual(replayed["result"], {"answers": {"q1": "选项A"}})
            self.assertIsNone(replayed["error"])

            # Repeating after delivery returns duplicate with the original result.
            dup = client2.request(
                "ask_user", {"questions": [{"id": "q1"}]}, call_id="call-replay-1"
            )
            self.assertEqual(dup["status"], "duplicate")
            self.assertEqual(dup["original_status"], "ok")
            self.assertTrue(dup["replayed"])
            self.assertEqual(dup["result"], {"answers": {"q1": "选项A"}})
            self.assertIsNone(dup["error"])

            # Same call_id with different args or different action must error.
            conflict_args = client2.request(
                "ask_user", {"questions": [{"id": "q2"}]}, call_id="call-replay-1"
            )
            self.assertEqual(conflict_args["status"], "error")
            self.assertEqual(conflict_args["error"]["code"], "call_id_conflict")

            conflict_action = client2.request(
                "submit_plan", {"questions": [{"id": "q1"}]}, call_id="call-replay-1"
            )
            self.assertEqual(conflict_action["status"], "error")
            self.assertEqual(conflict_action["error"]["code"], "call_id_conflict")

        # Bridge was invoked strictly once despite reconnect and retries.
        self.assertEqual(len(bridge.calls), 1)

    def test_disconnect_reconnect_reattaches_in_flight_call(self):
        started = threading.Event()
        release = threading.Event()
        bridge = FakeControlBridge()

        def blocking(action, args, binding):
            started.set()
            release.wait(3.0)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"resumed": True},
                "error": None,
            }

        bridge.set_behavior("propose_team", blocking)
        ct, proxy, _ = self.make_control_tunnel(bridge=bridge)

        c1 = mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0)
        self.addCleanup(c1.close)
        c1.connect()
        c1.send_request("propose_team", {"goal": "g1"}, call_id="in-flight-1")
        self.assertTrue(started.wait(2.0))
        proxy.drop_connections()
        c1.close()

        # Reconnect while the bridge call is still running and resend call_id.
        with mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0) as c2:
            c2.send_request("propose_team", {"goal": "g1"}, call_id="in-flight-1")
            time.sleep(0.05)
            release.set()
            receipt = c2.wait_receipt("in-flight-1", timeout=3.0)
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual(receipt["result"], {"resumed": True})

        self.assertEqual(len(bridge.calls), 1)

    def test_hello_replay_undelivered_waiting_status_and_client_auto_retry(self):
        started = threading.Event()
        release = threading.Event()
        bridge = FakeControlBridge()

        def waiting_ask(action, args, binding):
            started.set()
            release.wait(3.0)
            return {
                "status": "waiting",
                "call_id": binding["call_id"],
                "result": {"question_id": "q-wait-1"},
                "error": None,
            }

        bridge.set_behavior("ask_user", waiting_ask)
        ct, proxy, _ = self.make_control_tunnel(bridge=bridge)

        # Case 1: hello(replay_undelivered=True) recovers an undelivered waiting receipt.
        c1 = mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0)
        self.addCleanup(c1.close)
        c1.connect()
        c1.send_request("ask_user", {"q": 1}, call_id="wait-1")
        self.assertTrue(started.wait(2.0))
        proxy.drop_connections()
        c1.close()
        release.set()
        time.sleep(0.05)

        with mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0) as c2:
            ack = c2.connect(hello=True, replay_undelivered=True)
            self.assertEqual(ack["type"], "hello_ack")
            replayed = c2.wait_receipt("wait-1", timeout=2.0)
            self.assertEqual(replayed["status"], "waiting")
            self.assertTrue(replayed["replayed"])
            self.assertEqual(replayed["result"], {"question_id": "q-wait-1"})

        # Case 2: ControlClient.request(retries=2) auto-recovers on mid-flight drop.
        started2 = threading.Event()
        release2 = threading.Event()

        def flaky(action, args, binding):
            started2.set()
            release2.wait(3.0)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"recovered": True},
                "error": None,
            }

        bridge.set_behavior("get_context", flaky)

        def drop_once():
            if started2.wait(2.0):
                proxy.drop_connections()
                release2.set()

        dropper = threading.Thread(target=drop_once, daemon=True)
        dropper.start()
        with mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0) as c3:
            receipt = c3.request(
                "get_context", {"kind": "workflow"}, call_id="auto-1", retries=2
            )
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual(receipt["result"], {"recovered": True})
        dropper.join(timeout=2.0)
        context_calls = [c for c in bridge.calls if c[0] == "get_context"]
        self.assertEqual(len(context_calls), 1)

    def test_connection_replacement_invalidates_old_connection(self):
        ct, proxy, bridge = self.make_control_tunnel()
        c1 = mcp_tunnel.ControlClient(proxy.public_path, timeout=2.0)
        self.addCleanup(c1.close)
        ack1 = c1.connect()
        self.assertEqual(ack1["connection_epoch"], 1)
        self.assertEqual(c1.request("task_status", {}, call_id="ep-1")["status"], "ok")

        # New connection replaces c1 immediately.
        c2 = mcp_tunnel.ControlClient(proxy.public_path, timeout=2.0)
        self.addCleanup(c2.close)
        ack2 = c2.connect()
        self.assertEqual(ack2["connection_epoch"], 2)

        # Old connection c1 must fail and must never reach the bridge.
        with self.assertRaises(ConnectionError):
            c1.request("submit_plan", {"stale": True}, call_id="stale-1")
        self.assertEqual(len(bridge.calls), 1)

        # ControlTunnel.reconnect() replaces SSH forward AND invalidates c2.
        old_proc = ct.tunnel._proc
        gen = ct.reconnect()
        self.assertEqual(gen, 2)
        self.assertIsNotNone(old_proc.poll())
        with self.assertRaises(ConnectionError):
            c2.request("submit_plan", {"stale": True}, call_id="stale-2")
        self.assertEqual(len(bridge.calls), 1)

        # Fresh connection works and can still replay call from ep-1.
        with mcp_tunnel.ControlClient(proxy.public_path, timeout=2.0) as c3:
            self.assertGreater(c3.connection_epoch, 2)
            dup = c3.request("task_status", {}, call_id="ep-1")
            self.assertEqual(dup["status"], "duplicate")
            fresh = c3.request("task_status", {"n": 2}, call_id="ep-3")
            self.assertEqual(fresh["status"], "ok")
        self.assertEqual(len(bridge.calls), 2)

    def test_old_connection_cannot_affect_new_task_or_attempt(self):
        started1 = threading.Event()
        release1 = threading.Event()
        cancelled1 = threading.Event()
        bridge1 = FakeControlBridge()

        def blocked_old(action, args, binding):
            started1.set()
            release1.wait(3.0)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"from": "old_attempt"},
                "error": None,
            }

        bridge1.set_behavior("ask_user", blocked_old)
        bridge1.set_behavior("__cancel__", lambda _: cancelled1.set())

        binding1 = self.make_binding(
            session_id="sess-same",
            task_id="task-old",
            attempt_id="att-1",
            role="worker",
        )
        ct, proxy, _ = self.make_control_tunnel(binding=binding1, bridge=bridge1)

        old_client = mcp_tunnel.ControlClient(
            proxy.public_path, binding=binding1, timeout=2.0
        )
        self.addCleanup(old_client.close)
        old_client.connect()
        old_client.send_request("ask_user", {"q": "old"}, call_id="shared-id")
        self.assertTrue(started1.wait(2.0))

        # Replace attempt/task with a brand-new binding and bridge.
        bridge2 = FakeControlBridge()
        binding2 = self.make_binding(
            session_id="sess-same",
            task_id="task-new",
            attempt_id="att-2",
            role="host",
        )
        task_epoch = ct.replace_attempt(binding2, bridge=bridge2, reconnect=True)
        self.assertEqual(task_epoch, 2)
        self.assertTrue(cancelled1.wait(2.0))
        self.assertEqual(bridge1.cancelled[0]["task_id"], "task-old")
        self.assertEqual(bridge1.cancelled[0]["attempt_id"], "att-1")

        # Release the old bridge call late; it must never leak into the new task.
        release1.set()
        time.sleep(0.05)

        # Old client connection is dead and cannot affect bridge2.
        with self.assertRaises(ConnectionError):
            old_client.request("submit_plan", {"hijack": True}, call_id="hijack-1")

        # Even a brand new socket carrying old task_id/attempt_id is rejected on hello.
        stale_reconnector = mcp_tunnel.ControlClient(
            proxy.public_path, binding=binding1, timeout=2.0
        )
        self.addCleanup(stale_reconnector.close)
        err_ack = stale_reconnector.connect(hello=True)
        self.assertEqual(err_ack["status"], "error")
        self.assertEqual(err_ack["error"]["code"], "identity_mismatch")
        with self.assertRaises(ConnectionError):
            stale_reconnector.request("submit_plan", {"hijack": True}, call_id="hijack-2")
        self.assertEqual(bridge2.calls, [])

        # New task client succeeds cleanly even reusing call_id="shared-id".
        with mcp_tunnel.ControlClient(
            proxy.public_path, binding=binding2, timeout=2.0
        ) as new_client:
            receipt = new_client.request(
                "get_workflow", {"stage": "plan"}, call_id="shared-id"
            )
            self.assertEqual(receipt["status"], "ok")
            self.assertEqual(receipt["task_id"], "task-new")
            self.assertEqual(receipt["attempt_id"], "att-2")
            self.assertEqual(receipt["result"]["binding"]["role"], "host")
        self.assertEqual(len(bridge2.calls), 1)

    def test_cancellation_and_stop_semantics(self):
        started = threading.Event()
        release = threading.Event()
        cancelled = threading.Event()
        bridge = FakeControlBridge()

        def slow_call(action, args, binding):
            started.set()
            release.wait(3.0)
            return {
                "status": "ok",
                "call_id": binding["call_id"],
                "result": {"should_be_discarded": True},
                "error": None,
            }

        bridge.set_behavior("ask_user", slow_call)
        bridge.set_behavior("__cancel__", lambda _: cancelled.set())
        ct, proxy, _ = self.make_control_tunnel(bridge=bridge)

        with mcp_tunnel.ControlClient(proxy.public_path, timeout=3.0) as client:
            # 1. Cancel an in-flight call.
            client.send_request("ask_user", {"q": "cancel-me"}, call_id="c-in-flight")
            self.assertTrue(started.wait(2.0))
            cancel_receipt = client.cancel("c-in-flight", reason="user_cancelled")
            self.assertEqual(cancel_receipt["status"], "cancelled")
            self.assertEqual(cancel_receipt["call_id"], "c-in-flight")
            self.assertEqual(cancel_receipt["error"]["code"], "user_cancelled")
            self.assertTrue(cancelled.wait(2.0))

            # Release late bridge result; replay must stay cancelled.
            release.set()
            time.sleep(0.05)
            replay_cancelled = client.request(
                "ask_user", {"q": "cancel-me"}, call_id="c-in-flight"
            )
            self.assertEqual(replay_cancelled["status"], "cancelled")

            # 2. Pre-cancel tombstone prevents a delayed request from running.
            tombstone = client.cancel("c-future", reason="stopped_early")
            self.assertEqual(tombstone["status"], "cancelled")
            delayed = client.request("task_status", {}, call_id="c-future")
            self.assertEqual(delayed["status"], "cancelled")
            self.assertEqual(
                [c for c in bridge.calls if c[2]["call_id"] == "c-future"], []
            )

            # 3. Cancel after terminal "ok" does not overwrite terminal status.
            ok_receipt = client.request("task_status", {"done": 1}, call_id="c-done")
            self.assertEqual(ok_receipt["status"], "ok")
            after_done = client.cancel("c-done", reason="too_late")
            self.assertEqual(after_done["status"], "ok")

            # 4. Engine-side stop/cancel wakes a running call and blocks new calls.
            started2 = threading.Event()
            release2 = threading.Event()

            def wait_stop(action, args, binding):
                started2.set()
                release2.wait(3.0)
                return {
                    "status": "ok",
                    "call_id": binding["call_id"],
                    "result": {},
                    "error": None,
                }

            bridge.set_behavior("propose_team", wait_stop)
            bridge.set_behavior("__cancel__", lambda _: release2.set())
            client.send_request("propose_team", {"goal": "stop"}, call_id="c-stop")
            self.assertTrue(started2.wait(2.0))
            ct.cancel(reason="turn_stopped")
            stopped_receipt = client.wait_receipt("c-stop", timeout=2.0)
            self.assertEqual(stopped_receipt["status"], "cancelled")
            self.assertEqual(stopped_receipt["error"]["code"], "turn_stopped")

            blocked = client.request("task_status", {}, call_id="c-after-stop")
            self.assertEqual(blocked["status"], "cancelled")

    def test_desktop_mcp_and_internal_control_coexist_over_same_tunnel(self):
        jid = uuid.uuid4().hex
        remote_dir = Path(f"/tmp/liny-{jid}")
        self.addCleanup(lambda: shutil.rmtree(remote_dir, ignore_errors=True))

        def local_state(op, target_jid):
            d = Path(f"/tmp/liny-{target_jid}")
            if op == "mcp_prepare":
                d.mkdir(mode=0o700, exist_ok=True)
                return "ready"
            if op == "mcp_cleanup":
                if d.exists():
                    mcp_sock = d / "mcp.sock"
                    if mcp_sock.exists():
                        mcp_sock.unlink()
                    d.rmdir()
                return "removed"
            raise AssertionError(op)

        local_transport = SimpleNamespace(
            _id=transport._id,
            local=True,
            _state=local_state,
            Offline=transport.Offline,
        )

        # Start a local desktop MCP echo socket.
        desktop_sock = str(self.path / "desktop-hub.sock")
        desktop_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(desktop_srv.close)
        desktop_srv.bind(desktop_sock)
        desktop_srv.listen(4)
        desktop_srv.settimeout(0.1)
        desktop_stop = threading.Event()
        self.addCleanup(desktop_stop.set)

        def desktop_loop():
            while not desktop_stop.is_set():
                try:
                    conn, _ = desktop_srv.accept()
                except TimeoutError:
                    continue
                except OSError:
                    return
                with conn:
                    req = conn.recv(4096)
                    if req:
                        conn.sendall(b"desktop:" + req)

        desktop_thread = threading.Thread(target=desktop_loop, daemon=True)
        desktop_thread.start()
        self.addCleanup(lambda: desktop_thread.join(timeout=1.0))

        bridge = FakeControlBridge()
        binding = self.make_binding(task_id=jid)
        with mcp_tunnel.ControlTunnel(
            local_transport,
            jid,
            binding=binding,
            bridge=bridge,
            desktop_socket=desktop_sock,
        ) as ct:
            ct.ensure()
            self.assertEqual(ct.remote_desktop_socket, f"/tmp/liny-{jid}/mcp.sock")
            self.assertEqual(ct.remote_control_socket, f"/tmp/liny-{jid}/control.sock")

            # Use desktop MCP channel directly via /tmp/liny-{jid}/mcp.sock.
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as dpeer:
                dpeer.settimeout(2.0)
                dpeer.connect(ct.remote_desktop_socket)
                dpeer.sendall(b"ping")
                self.assertEqual(dpeer.recv(64), b"desktop:ping")

            # Use internal control channel via /tmp/liny-{jid}/control.sock.
            with mcp_tunnel.ControlClient(ct.remote_control_socket, timeout=2.0) as cpeer:
                res = cpeer.request("get_workspace", {}, call_id="coexist-1")
                self.assertEqual(res["status"], "ok")
                self.assertEqual(cpeer.ping("p1")["type"], "pong")

            # Cancel control channel; desktop channel stays functional until close.
            ct.cancel(reason="control_only_cancel")
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as dpeer:
                dpeer.settimeout(2.0)
                dpeer.connect(ct.remote_desktop_socket)
                dpeer.sendall(b"still-up")
                self.assertEqual(dpeer.recv(64), b"desktop:still-up")

        self.assertFalse(remote_dir.exists())

    def test_resource_release_and_no_thread_or_socket_leaks(self):
        for round_idx in range(3):
            started = threading.Event()
            unblock = threading.Event()
            bridge = FakeControlBridge()
            bridge.set_behavior(
                "ask_user",
                lambda a, args, b, s=started, u=unblock: (
                    s.set(),
                    u.wait(2.0),
                    {"status": "ok", "call_id": b["call_id"], "result": {}, "error": None},
                )[-1],
            )
            bridge.set_behavior("__cancel__", lambda _, u=unblock: u.set())

            jid = uuid.uuid4().hex
            ct = mcp_tunnel.ControlTunnel(
                self.ssh_transport,
                jid,
                binding=self.make_binding(task_id=jid, attempt_id=f"att-{round_idx}"),
                bridge=bridge,
            )
            self.addCleanup(ct.close)
            ct.ensure()
            proc = ct.tunnel._proc
            sock_path = Path(ct.local_control_socket)
            sock_dir = sock_path.parent
            self.assertTrue(sock_path.is_socket())

            peer = mcp_tunnel.ControlClient(ct.local_control_socket, timeout=2.0)
            self.addCleanup(peer.close)
            peer.connect()
            peer.send_request("ask_user", {"round": round_idx}, call_id="c-release")
            self.assertTrue(started.wait(2.0))

            ct.close()
            ct.close()  # idempotent
            self.assertTrue(ct.closed)
            self.assertIsNotNone(proc.poll())
            self.assertFalse(sock_path.exists())
            self.assertFalse(sock_dir.exists())
            self.assertFalse(ct.channel._accept_thread.is_alive())
            self.assertEqual(len(ct.channel._threads), 0)
            self.assertEqual(self.states[-1], ("mcp_cleanup", jid))

            # Connected peer observes cancelled receipt or EOF and then closes.
            try:
                frame = peer.recv_frame(timeout=1.0)
                self.assertEqual(frame["status"], "cancelled")
                with self.assertRaises(ConnectionError):
                    peer.recv_frame(timeout=1.0)
            except ConnectionError:
                pass
            finally:
                peer.close()

    def test_partial_client_frame_bridge_error_sanitization_and_invalid_receipt(self):
        bridge = FakeControlBridge()

        def secret_boom(action, args, binding):
            raise RuntimeError("SECRET_TOKEN_DO_NOT_LEAK")

        def bad_status(action, args, binding):
            return {"status": "bogus", "call_id": binding["call_id"]}

        def wrong_call_id(action, args, binding):
            return {"status": "ok", "call_id": "other-id", "result": {}}

        bridge.set_behavior("boom", secret_boom)
        bridge.set_behavior("bad_status", bad_status)
        bridge.set_behavior("wrong_id", wrong_call_id)
        ct, proxy, _ = self.make_control_tunnel(bridge=bridge)

        # Send a truncated partial client frame and disconnect abruptly.
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as raw:
            raw.connect(proxy.public_path)
            raw.sendall(b'{"version":1,"type":"request","call_id":"half","act')

        # Next connection must not inherit partial bytes and handles errors cleanly.
        with mcp_tunnel.ControlClient(proxy.public_path, timeout=2.0) as client:
            r_boom = client.request("boom", {}, call_id="c-boom")
            self.assertEqual(r_boom["status"], "error")
            self.assertEqual(r_boom["error"]["code"], "bridge_error")
            self.assertNotIn("SECRET_TOKEN_DO_NOT_LEAK", json.dumps(r_boom))

            r_bad = client.request("bad_status", {}, call_id="c-bad")
            self.assertEqual(r_bad["status"], "error")
            self.assertEqual(r_bad["error"]["code"], "invalid_receipt")

            r_wrong = client.request("wrong_id", {}, call_id="c-wrong")
            self.assertEqual(r_wrong["status"], "error")
            self.assertEqual(r_wrong["error"]["code"], "call_id_mismatch")

            # Raw malformed JSON line produces invalid_frame without killing connection.
            client._sock.sendall(b"not-json\n")
            err = client.recv_frame(timeout=2.0)
            self.assertEqual(err["status"], "error")
            self.assertEqual(err["error"]["code"], "invalid_frame")
            self.assertEqual(client.ping("after-err")["type"], "pong")

        self.assertEqual(len(bridge.calls), 3)


if __name__ == "__main__":
    unittest.main()
