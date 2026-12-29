"""Exercise the real Perl controller and bridge against a temporary Claude and UNIX socket."""

from __future__ import annotations

import json
import os
import select
import socket
import subprocess
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REMOTE = Path(__file__).resolve().parents[1] / "Backend" / "remote"
WORKER = str(REMOTE / "worker.pl")
PERL = "/usr/bin/perl"
CLI = r"""
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
if args == ["auth", "status"]:
    print(json.dumps(dict(loggedIn=True, authMethod="claude.ai",
          apiProvider=os.environ.get("TEST_PROVIDER", "firstParty"), subscriptionType="max")))
    sys.exit(0)
home = Path.home()
(home / "args").write_text(json.dumps(args))
json.load(sys.stdin)
if "--mcp-config" in args:
    assert os.environ["CLAUDE_CODE_DISABLE_ARTIFACT"] == "1"
    cfg = json.loads(args[args.index("--mcp-config") + 1])
    assert list(cfg["mcpServers"]) == ["liny"]
    transport = cfg["mcpServers"]["liny"]
    pipe = [transport["command"], *transport["args"]]
    reply = subprocess.run(pipe, input=(home / "request").read_bytes(),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=8, check=True)
    assert not reply.stderr
    (home / "response").write_bytes(reply.stdout)
key = "--resume" if "--resume" in args else "--session-id"
print(json.dumps({"type":"result","subtype":"success","session_id":args[args.index(key)+1]}))
"""


@unittest.skipUnless(sys.platform == "darwin" and Path(PERL).exists(), "macOS worker")
class DesktopBridgeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="liny mcp ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin"}
        self.root = self.home / ".local/share/minicode/v1"
        self.jid = uuid.uuid4().hex
        self.sid = uuid.uuid4().hex
        self.job = self.root / "jobs" / self.jid
        self.sockdir = Path("/tmp") / ("liny-" + self.jid)
        self.socket = self.sockdir / "mcp.sock"
        self.assertFalse(self.sockdir.exists())
        self.addCleanup(self.remove_socket)
        cli = self.home / ".local/bin/claude"
        cli.parent.mkdir(parents=True)
        cli.write_text("#!" + sys.executable + "\n" + CLI)
        cli.chmod(0o700)
        (self.root / "sessions" / self.sid).mkdir(parents=True)
        (self.job / "base").mkdir(parents=True)
        (self.job / "message").write_text(
            '{"type":"user","message":{"role":"user","content":[]}}\n'
        )
        self.config()

    def remove_socket(self):
        if self.sockdir.is_symlink():
            self.sockdir.unlink()
        elif self.sockdir.is_dir():
            self.socket.unlink(missing_ok=True)
            self.sockdir.rmdir()

    def config(self, mode="agent", mcp=True):
        options = dict(mode=mode, sid=self.sid)
        if mcp is not None:
            options["mcp"] = mcp
        (self.job / "options").write_text(json.dumps(options))

    def run_perl(self, *args, check=True):
        return subprocess.run(
            [PERL, *args],
            env=self.env,
            cwd=self.home,
            check=check,
            input=b"",
            capture_output=True,
            timeout=12,
        )

    def control(self, op, check=True):
        return self.run_perl(str(REMOTE / "control.pl"), op, self.jid, check=check)

    def listen(self):
        self.assertEqual(self.control("mcp_prepare").stdout, b"ready\n")
        self.assertEqual(self.sockdir.stat().st_mode & 0o777, 0o700)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(listener.close)
        listener.bind(str(self.socket))
        listener.listen(2)
        listener.settimeout(5)
        return listener

    def test_worker_uses_only_its_bridge_and_drains_both_directions(self):
        listener = self.listen()
        self.assertEqual(self.control("mcp_prepare").stdout, b"ready\n")
        request = (
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "method": "tools/call",
                    "params": {"name": "桌面", "data": "A" * 800000},
                },
                ensure_ascii=False,
            ).encode()
            + b"\n"
        )
        (self.home / "request").write_bytes(request)
        response = (
            json.dumps({"jsonrpc": "2.0", "result": "B" * 1100000}).encode() + b"\n"
        )
        trailer = b'{"jsonrpc":"2.0","result":"received EOF"}\n'

        def broker():
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(4)
                # Write before reading to exercise backpressure on both pipes.
                conn.sendall(response)
                data = bytearray()
                while block := conn.recv(16384):
                    data.extend(block)
                conn.sendall(trailer)
                return data

        with ThreadPoolExecutor(1) as pool:
            result = pool.submit(broker)
            worker = self.run_perl(WORKER, self.job, check=False)
            self.assertEqual(worker.returncode, 0, worker.stderr)
            self.assertEqual(result.result(timeout=6), request)
        self.assertEqual((self.home / "response").read_bytes(), response + trailer)
        self.assertEqual((self.job / "status").read_text().strip(), "ok")
        args = json.loads((self.home / "args").read_text())
        self.assertIn("--strict-mcp-config", args)
        self.assertNotIn("mcp__*", args)
        allowed = args[args.index("--allowedTools") + 1].split(",")
        self.assertEqual(
            [name for name in allowed if name.startswith("mcp__")], ["mcp__liny__*"]
        )
        cfg = json.loads(args[args.index("--mcp-config") + 1])
        self.assertEqual(
            cfg,
            {
                "mcpServers": {
                    "liny": {
                        "command": PERL,
                        "args": [WORKER, "--mcp", self.jid],
                        "type": "stdio",
                    }
                }
            },
        )
        self.assertFalse((self.job / "result" / ".mcp.json").exists())
        self.assertNotEqual(
            self.run_perl(WORKER, "--mcp", self.jid, check=False).returncode, 0
        )
        self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")
        self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")
        self.assertFalse(self.sockdir.exists())

    def test_read_only_edit_and_old_jobs_remain_isolated(self):
        for mode, value in [
            ("ask", True),
            ("edit", True),
            ("agent", None),
            ("agent", False),
            ("agent", "true"),
        ]:
            with self.subTest(mode=mode, value=value):
                self.config(mode, value)
                self.run_perl(WORKER, self.job)
                args = json.loads((self.home / "args").read_text())
                self.assertIn("--strict-mcp-config", args)
                self.assertEqual(args[args.index("--disallowedTools") + 1], "mcp__*")
                self.assertNotIn("--mcp-config", args)
                self.assertNotIn("mcp__liny", " ".join(args))
                (self.job / "result").rename(self.job / "base")
                (self.job / "started").rmdir()
                (self.job / "status").unlink()
                (self.job / "stream").unlink()

    def test_no_external_auth_provider(self):
        self.listen()
        self.env["TEST_PROVIDER"] = "external"
        self.assertNotEqual(self.run_perl(WORKER, self.job, check=False).returncode, 0)
        self.assertEqual((self.job / "status").read_text().strip(), "wrong_provider")
        self.assertFalse((self.home / "args").exists())

    def test_invalid_unowned_and_missing_endpoints(self):
        self.assertNotEqual(
            self.run_perl(WORKER, "--mcp", "../other", check=False).returncode, 0
        )
        self.sockdir.symlink_to(self.home, target_is_directory=True)
        self.assertNotEqual(self.control("mcp_prepare", check=False).returncode, 0)
        self.assertNotEqual(self.control("mcp_cleanup", check=False).returncode, 0)
        self.sockdir.unlink()
        self.sockdir.mkdir(mode=0o700)
        self.sockdir.chmod(0o755)
        self.assertNotEqual(self.control("mcp_prepare", check=False).returncode, 0)
        self.sockdir.chmod(0o700)
        self.socket.write_text("keep")
        self.assertNotEqual(self.control("mcp_cleanup", check=False).returncode, 0)
        self.assertEqual(self.socket.read_text(), "keep")
        self.socket.unlink()
        self.assertNotEqual(self.run_perl(WORKER, self.job, check=False).returncode, 0)
        self.assertEqual((self.job / "status").read_text().strip(), "mcp_unavailable")
        self.assertFalse((self.home / "args").exists())

    def start_bridge(self):
        (self.job / "started").mkdir()
        child = self.enterContext(
            subprocess.Popen(
                [PERL, WORKER, "--mcp", self.jid],
                env=self.env,
                cwd=self.home,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                bufsize=0,
            )
        )
        self.addCleanup(lambda: child.kill() if child.poll() is None else None)
        return child

    def frame(self, stream):
        # Check readability before each byte so a truncated line cannot hang the test.
        data = bytearray()
        while not data.endswith(b"\n"):
            self.assertTrue(
                select.select([stream], [], [], 4)[0], "bridge did not answer"
            )
            part = os.read(stream.fileno(), 1)
            self.assertTrue(part, "bridge closed the original connection")
            data.extend(part)
        return json.loads(data)

    def request(self, child, ident, method):
        params = {}
        if method == "tools/call":
            params = {"name": "macbook_exec", "arguments": {"token": ident}}
        row = {"jsonrpc": "2.0", "id": ident, "method": method, "params": params}
        child.stdin.write(json.dumps(row).encode() + b"\n")
        return row

    def respond(self, peer, child, request, result):
        # Matching the complete next frame catches a replay of an earlier tool call.
        self.assertEqual(self.frame(peer), request)
        reply = {"jsonrpc": "2.0", "id": request["id"], "result": result}
        peer.sendall(json.dumps(reply).encode() + b"\n")
        self.assertEqual(self.frame(child.stdout), reply)

    def test_initial_handshake_waits_for_socket(self):
        self.assertEqual(self.control("mcp_prepare").stdout, b"ready\n")
        child = self.start_bridge()
        request = self.request(child, 1, "initialize")
        with self.assertRaises(subprocess.TimeoutExpired):
            child.wait(timeout=0.25)
        with self.listen().accept()[0] as peer:
            self.respond(peer, child, request, {"capabilities": {"tools": {}}})

    def reconnect(self, interruption):
        first = self.listen()
        child = self.start_bridge()
        request = self.request(child, 1, "initialize")
        with first.accept()[0] as peer:
            self.respond(peer, child, request, {"capabilities": {"tools": {}}})
            call = self.request(child, "first", "tools/call")
            if interruption == "completed":
                self.respond(peer, child, call, {"content": []})
            else:
                # The Mac received the entire call. Its effects may already exist.
                self.assertEqual(self.frame(peer), call)
                if interruption == "partial":
                    peer.sendall(b'{"jsonrpc":"2.0","id":"first","result":{"content":[')
        first.close()
        self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")
        second = self.listen()
        self.assertIsNone(child.poll(), "lost stdio bridge when the forward closed")
        if interruption != "completed":
            lost = self.frame(child.stdout)
            self.assertEqual(lost.get("id"), "first")
            self.assertTrue(lost.get("error") or lost.get("result", {}).get("isError"))
        listing = self.request(child, 3, "tools/list")
        with second.accept()[0] as peer:
            self.respond(peer, child, listing, {"tools": [{"name": "macbook_exec"}]})
            new = self.request(child, 4, "tools/call")
            self.respond(
                peer, child, new, {"content": [{"type": "text", "text": "new"}]}
            )

    def test_reconnect_after_completed_tool(self):
        self.reconnect("completed")

    def test_reconnect_does_not_replay_unanswered_tool(self):
        self.reconnect("unanswered")

    def test_reconnect_discards_partial_response(self):
        self.reconnect("partial")

    def test_disconnect_reports_only_unanswered_ids_and_skips_notifications(self):
        listener = self.listen()
        child = self.start_bridge()
        with listener.accept()[0] as peer:
            for key in [0, "保存", 42]:
                row = self.request(child, key, "tools/call")
                self.assertEqual(self.frame(peer), row)
                if key == 0:
                    notice = {"jsonrpc": "2.0", "method": "notifications/initialized"}
                    child.stdin.write(json.dumps(notice).encode() + b"\n")
                    self.assertEqual(self.frame(peer), notice)
            ok = {"jsonrpc": "2.0", "id": 0, "result": {"content": []}}
            peer.sendall(json.dumps(ok).encode() + b'\n{"jsonrpc":"2.0","id":"')
        listener.close()
        self.assertEqual(self.frame(child.stdout), ok)
        for key in ["保存", 42]:
            lost = self.frame(child.stdout)
            self.assertEqual(lost["id"], key)
            self.assertIn("结果未知", lost["error"]["message"])
        self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")
        fresh = self.request(child, 43, "tools/list")
        with self.listen().accept()[0] as peer:
            self.respond(peer, child, fresh, {"tools": []})

    def test_running_bridge_exits_on_cancellation(self):
        listener = self.listen()
        (self.job / "started").mkdir()
        with subprocess.Popen(
            [PERL, WORKER, "--mcp", self.jid],
            env=self.env,
            cwd=self.home,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ) as child:
            try:
                conn, _ = listener.accept()
                with conn:
                    conn.settimeout(3)
                    (self.job / "status").write_text("cancelled\n")
                    self.assertEqual(child.wait(timeout=4), 0)
                    self.assertEqual(conn.recv(1), b"")
            finally:
                if child.poll() is None:
                    child.kill()

    def test_repeated_disconnects_do_not_replay_or_mix_command_receipts(self):
        listener = self.listen()
        child = self.start_bridge()
        for ident in (0, "0", "保存"):
            with listener.accept()[0] as peer:
                # The very next frame must be new, even after a partial reply.
                call = self.request(child, ident, "tools/call")
                self.assertEqual(self.frame(peer), call)
                if ident == "0":
                    peer.sendall(b'{"jsonrpc":"2.0","id":"0","result":')
            lost = self.frame(child.stdout)
            self.assertEqual(lost["id"], ident)
            self.assertIn("结果未知", lost["error"]["message"])

        with listener.accept()[0] as peer:
            fresh = self.request(child, 4, "tools/call")
            self.respond(
                peer, child, fresh, {"content": [{"type": "text", "text": "新回执"}]}
            )

    def test_non_agent_internal_tools_work_without_desktop_and_block_desktop_calls(self):
        for mode, expected_tools in (
            ("ask", "Read,Glob,Grep"),
            ("edit", "Read,Glob,Grep,Edit,Write"),
        ):
            with self.subTest(mode=mode):
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.jid = self.job.name
                self.sockdir = Path("/tmp") / ("liny-" + self.jid)
                self.socket = self.sockdir / "mcp.sock"
                self.addCleanup(self.remove_socket)
                (self.job / "base").mkdir(parents=True)
                (self.job / "message").write_text(
                    '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"查进度"}]}}\n'
                )
                (self.job / "options").write_text(
                    json.dumps(
                        {
                            "protocol": 1,
                            "mode": mode,
                            "sid": self.sid,
                            "tools": {
                                "desktop": False,
                                "internal": ["ask_user", "liny_get_context"],
                            },
                            "runtime": {
                                "role": "host",
                                "instructions": "使用内部工具查询资料。",
                            },
                        }
                    )
                )
                listener = self.listen()
                blocked_call = {
                    "jsonrpc": "2.0",
                    "id": "blk",
                    "method": "tools/call",
                    "params": {"name": "desktop_click", "arguments": {"x": 1}},
                }
                allowed_call = {
                    "jsonrpc": "2.0",
                    "id": "ok1",
                    "method": "tools/call",
                    "params": {"name": "ask_user", "arguments": {"questions": []}},
                }
                (self.home / "request").write_bytes(
                    (json.dumps(blocked_call) + "\n" + json.dumps(allowed_call) + "\n").encode()
                )
                hub_reply = {
                    "jsonrpc": "2.0",
                    "id": "ok1",
                    "result": {"content": [{"type": "text", "text": '{"status":"waiting"}'}]},
                }
                received = []

                def broker():
                    conn, _ = listener.accept()
                    with conn:
                        conn.settimeout(4)
                        data = b""
                        while not data.endswith(b"\n"):
                            chunk = conn.recv(4096)
                            if not chunk:
                                break
                            data += chunk
                        received.append(json.loads(data))
                        conn.sendall((json.dumps(hub_reply) + "\n").encode())
                        while conn.recv(4096):
                            pass

                with ThreadPoolExecutor(1) as pool:
                    fut = pool.submit(broker)
                    worker = self.run_perl(WORKER, self.job, check=False)
                    fut.result(timeout=5)
                self.assertEqual(worker.returncode, 0, worker.stderr)
                self.assertEqual((self.job / "status").read_text().strip(), "ok")
                # Only the whitelisted internal tool reached the hub socket; desktop_click was blocked.
                self.assertEqual(received, [allowed_call])
                replies = [
                    json.loads(line)
                    for line in (self.home / "response").read_bytes().splitlines()
                ]
                self.assertEqual(len(replies), 2)
                self.assertEqual(replies[0]["id"], "blk")
                self.assertEqual(replies[0]["error"]["code"], -32601)
                self.assertEqual(replies[1], hub_reply)
                args = json.loads((self.home / "args").read_text())
                self.assertEqual(args[args.index("--tools") + 1], expected_tools)
                allowed = args[args.index("--allowedTools") + 1].split(",")
                self.assertEqual(
                    allowed,
                    expected_tools.split(",") + ["mcp__liny__ask_user", "mcp__liny__liny_get_context"],
                )
                self.assertNotIn("mcp__liny__*", allowed)
                sys_prompt = args[args.index("--append-system-prompt") + 1]
                self.assertIn("使用内部工具查询资料。", sys_prompt)
                self.assertNotIn("desktop actions", sys_prompt)
                self.assertNotIn("macbook_exec", sys_prompt)
                # control.pl live_check stays inactive in non-agent internal-only mode.
                self.assertEqual(
                    self.run_perl(str(REMOTE / "control.pl"), "live_check", self.jid, self.sid).stdout,
                    b"inactive\n",
                )
                self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")

    def test_internal_mcp_missing_socket_and_invalid_tool_rejected(self):
        (self.job / "options").write_text(
            json.dumps(
                {
                    "protocol": 1,
                    "mode": "ask",
                    "sid": self.sid,
                    "tools": {"internal": ["ask_user"]},
                }
            )
        )
        (self.job / "message").write_text(
            '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"q"}]}}\n'
        )
        self.assertNotEqual(self.run_perl(WORKER, self.job, check=False).returncode, 0)
        self.assertEqual((self.job / "status").read_text().strip(), "mcp_unavailable")
        self.assertFalse((self.home / "args").exists())

        # Invalid tool name in options is rejected by both worker and bridge.
        (self.job / "status").unlink()
        (self.job / "started").rmdir()
        (self.job / "options").write_text(
            json.dumps(
                {
                    "protocol": 1,
                    "mode": "ask",
                    "sid": self.sid,
                    "tools": {"internal": ["desktop_click"]},
                }
            )
        )
        self.listen()
        self.assertNotEqual(self.run_perl(WORKER, self.job, check=False).returncode, 0)
        self.assertEqual((self.job / "status").read_text().strip(), "invalid_input")
        (self.job / "status").unlink()
        self.assertNotEqual(
            self.run_perl(WORKER, "--mcp", self.jid, check=False).returncode, 0
        )


    def test_agent_mode_internal_only_vs_coexisting_desktop(self):
        (self.job / "message").write_text(
            '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"q"}]}}\n'
        )
        def accept_and_close(sock):
            conn, _ = sock.accept()
            with conn:
                while conn.recv(4096):
                    pass

        # 1) Agent mode with internal tools ONLY (desktop disabled)
        (self.job / "options").write_text(
            json.dumps(
                {
                    "protocol": 1,
                    "mode": "agent",
                    "sid": self.sid,
                    "tools": {"desktop": False, "internal": ["submit_plan", "send_message"]},
                }
            )
        )
        listener = self.listen()
        (self.home / "request").write_bytes(b"")
        with ThreadPoolExecutor(1) as pool:
            fut = pool.submit(accept_and_close, listener)
            worker = self.run_perl(WORKER, self.job, check=False)
            fut.result(timeout=5)
        listener.close()
        self.assertEqual(worker.returncode, 0, worker.stderr)
        args = json.loads((self.home / "args").read_text())
        self.assertIn("Bash", args[args.index("--tools") + 1])
        allowed = args[args.index("--allowedTools") + 1].split(",")
        self.assertNotIn("mcp__liny__*", allowed)
        self.assertIn("mcp__liny__submit_plan", allowed)
        self.assertIn("mcp__liny__send_message", allowed)
        sys_prompt = args[args.index("--append-system-prompt") + 1]
        self.assertNotIn("desktop actions", sys_prompt)

        # 2) Agent mode with BOTH desktop and internal tools coexisting
        (self.job / "result").rename(self.job / "base")
        (self.job / "started").rmdir()
        (self.job / "status").unlink()
        (self.job / "stream").unlink()
        self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")
        (self.job / "options").write_text(
            json.dumps(
                {
                    "protocol": 1,
                    "mode": "agent",
                    "sid": self.sid,
                    "mcp": True,
                    "tools": {"desktop": True, "internal": ["ask_user"]},
                }
            )
        )
        listener = self.listen()
        with ThreadPoolExecutor(1) as pool:
            fut = pool.submit(accept_and_close, listener)
            worker = self.run_perl(WORKER, self.job, check=False)
            fut.result(timeout=5)
        listener.close()
        self.assertEqual(worker.returncode, 0, worker.stderr)
        args = json.loads((self.home / "args").read_text())
        self.assertIn("mcp__liny__*", args[args.index("--allowedTools") + 1].split(","))
        self.assertIn("desktop actions", args[args.index("--append-system-prompt") + 1])

    def test_internal_only_bridge_reconnect_non_replay_and_cancel(self):
        (self.job / "options").write_text(
            json.dumps(
                {
                    "protocol": 1,
                    "mode": "ask",
                    "sid": self.sid,
                    "tools": {"desktop": False, "internal": ["ask_user"]},
                }
            )
        )
        # Missing socket fails fast with mcp_unavailable before CLI.
        self.assertNotEqual(self.run_perl(WORKER, self.job, check=False).returncode, 0)
        self.assertEqual((self.job / "status").read_text().strip(), "mcp_unavailable")
        self.assertFalse((self.home / "args").exists())
        (self.job / "started").rmdir()
        (self.job / "status").unlink()

        first = self.listen()
        child = self.start_bridge()
        call = {
            "jsonrpc": "2.0",
            "id": "q1",
            "method": "tools/call",
            "params": {"name": "ask_user", "arguments": {"questions": []}},
        }
        with first.accept()[0] as peer:
            child.stdin.write((json.dumps(call) + "\n").encode())
            self.assertEqual(self.frame(peer), call)
        first.close()
        lost = self.frame(child.stdout)
        self.assertEqual(lost["id"], "q1")
        self.assertIn("结果未知", lost["error"]["message"])
        self.assertEqual(self.control("mcp_cleanup").stdout, b"removed\n")
        second = self.listen()
        # Next call arrives without replaying q1; then cancellation exits bridge cleanly.
        call2 = {
            "jsonrpc": "2.0",
            "id": "q2",
            "method": "tools/call",
            "params": {"name": "ask_user", "arguments": {"questions": [{"id": "a"}]}},
        }
        with second.accept()[0] as peer:
            child.stdin.write((json.dumps(call2) + "\n").encode())
            self.respond(peer, child, call2, {"content": [{"type": "text", "text": "ok"}]})
            (self.job / "status").write_text("cancelled\n")
            self.assertEqual(child.wait(timeout=4), 0)


if __name__ == "__main__":
    unittest.main()
