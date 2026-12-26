"""Managed process integration. LINY_TEST_ENGINE optionally selects a packaged MiniEngine."""
import contextlib
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1] / "Backend"
sys.path.insert(0, str(BACKEND))
import agent_routing  # noqa: E402
import engine  # noqa: E402
import provider_registry as providers  # noqa: E402
import transport  # noqa: E402


def uid():
    return uuid.uuid4().hex


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.serve(None)

    def do_POST(self):
        self.serve(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))

    def serve(self, body):
        self.server.record.append((self.path, self.headers.get("Authorization"), body))
        if body is None:
            response = dict(data=[dict(id="org/demo:2"), dict(id="org/demo:3")])
        else:
            response = dict(choices=[dict(message=dict(content="模拟回复" + str(len(self.server.record))))])
        data = json.dumps(response).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class ModelSources(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.store = self.root / "store"
        self.project = self.root / "sample"
        self.project.mkdir()
        self.enterContext(patch.object(providers, "_PROVIDERS", dict(providers._PROVIDERS)))
        self.source = dict(
            id="test-box", title="本地示例", baseURL="http://localhost:7777/v1", protocol="openai",
            models=["org/demo:2", "org/demo:3"], apiKey="synthetic-custom-key", stream=False, tools=False,
        )
        self.sid = uid()
        self.public = []

    def config(self, *profiles, target="builder"):
        return dict(
            op="configureAgents", customProviders=list(profiles), enabled=[row["id"] for row in profiles],
            claudeTarget=target, deepseekKey="unused-service-secret",
        )

    def message(self, **more):
        return dict(op="send", sid=self.sid, jid=uid(), project=str(self.project), prompt="示例", mode="ask",
                    provider=self.source["id"], model="", agentPresets=[], modelCatalog={}) | more

    def test_switch_target_and_edit_without_crossing_origins(self):
        app = engine.Engine(self.store, transport, self.public.append)
        self.addCleanup(app.shutdown)
        app.configure_agents(self.config(self.source))
        old = engine.new_turn(self.message(provider="claude"), self.store)
        app.bind_sources(old)
        self.assertEqual(app.route(old).target, "builder")
        api = engine.new_turn(self.message(), self.store)
        app.bind_sources(api)
        self.assertEqual(api["model"], "org/demo:2")
        app.require_enabled(api)
        for invalid in (dict(id="codex"), dict(id="../bad"), dict(baseURL="https://api.invalid/?key=bad")):
            with self.assertRaises(ValueError):
                app.configure_agents(self.config(self.source | invalid, target=""))
            self.assertEqual(app.transport.target, "builder")
        app.configure_agents(self.config(self.source | dict(baseURL="https://new.example/v2"), target=""))
        current = engine.new_turn(self.message(provider="claude"), self.store)
        app.bind_sources(current)
        self.assertTrue(app.route(current).local)
        self.assertEqual(app.route(old).target, "builder")
        member = engine.new_turn(self.message(provider="claude"), self.store)
        app.bind_sources(member, old)
        self.assertEqual(app.route(member).target, "builder")
        old.update(phase="done", _initialized=True, started=0)
        app.turns[old["jid"]] = old
        self.assertFalse(app.continuation(current, False)[0])
        old.pop("_claudeTarget")
        self.assertFalse(app.continuation(current, False)[0])
        app.configure_agents(self.config(self.source, target="second") | {"legacyClaudeTarget": "builder"})
        current["_claudeTarget"] = "second"
        self.assertFalse(app.continuation(current, False)[0])
        current["_claudeTarget"] = "builder"
        self.assertTrue(app.continuation(current, False)[0])
        app.configure_agents(self.config(self.source | dict(baseURL="https://new.example/v2"), target=""))
        self.assertTrue(providers.get("test-box").public()["custom"])
        with self.assertRaisesRegex(ValueError, "地址已更改"):
            app.require_enabled(api)
        self.assertNotIn("synthetic", json.dumps(providers.catalog()))
        self.assertFalse(providers.supports_mcp("test-box", "agent"))
        self.assertEqual(providers.get("test-box").modes, ("ask",))
        with self.assertRaises(ValueError):
            providers.probe("test-box", profile=self.source | dict(id="somebody-else"))
        with self.assertRaises(ValueError):
            engine.new_turn(self.message(model="../bad"), self.store)
        with self.assertRaises(ValueError):
            engine.new_turn(self.message(mode="agent"), self.store)

    def test_dynamic_agent_routing_and_removed_providers(self):
        app = engine.Engine(self.store, transport, self.public.append)
        self.addCleanup(app.shutdown)
        app.configure_agents(self.config(self.source))
        presets = [dict(provider="test-box", model="org/demo:2", effort="")]
        catalog = {"test-box": self.source["models"]}
        for prompt in ["让本地示例检查覆盖率", "请 @test-box 检查覆盖率", "请 @org/demo:3 检查覆盖率"]:
            with self.subTest(prompt=prompt):
                group = agent_routing.plan(prompt, "codex", "", set(app.enabled), presets, catalog, [])
                self.assertEqual([row["provider"] for row in group], ["test-box"])
                self.assertEqual(group[0]["model"], "org/demo:3" if ":3" in prompt else "org/demo:2")
        app.configure_agents(self.config())
        self.assertNotIn("test-box", providers.ids())
        self.assertNotIn("test-box", app.runners.profiles)
        self.assertEqual(agent_routing.plan("让本地示例检查覆盖率", "codex", "", set(), [], {}, []), [])

    @contextlib.contextmanager
    def process(self, *profiles):
        binary = os.environ.get("LINY_TEST_ENGINE")
        exe = [binary] if binary else [sys.executable, "-B", str(BACKEND / "engine.py")]
        with subprocess.Popen(
            [*exe, "--store", str(self.store), "--managed"], cwd=self.root,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ) as proc:
            self.proc, self.inbox = proc, queue.Queue()

            def pump():
                for line in proc.stdout:
                    self.inbox.put(json.loads(line))
                self.inbox.put({"kind": "terminated"})

            reader = threading.Thread(target=pump, daemon=True)
            reader.start()
            try:
                self.send(self.config(*profiles))
                self.until("ready")
                yield
            finally:
                if proc.poll() is None:
                    self.send(dict(op="quit"))
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    raise
                reader.join(2)
                stderr = proc.stderr.read()
                self.assertEqual(proc.returncode, 0, stderr.decode()[:350])
                self.assertNotIn(b"synthetic-custom-key", stderr)

    def send(self, row):
        self.proc.stdin.write(json.dumps(row).encode() + b"\n")
        self.proc.stdin.flush()

    def until(self, kind, jid=None):
        until = time.monotonic() + 40
        while True:
            row = self.inbox.get(timeout=max(until - time.monotonic(), 0.1))
            self.public.append(row)
            self.assertNotIn(row["kind"], ("problem", "terminated"), row.get("message"))
            if row["kind"] != kind:
                continue
            if jid:
                turn = row["turn"]
                if turn["jid"] != jid or turn["phase"] not in engine.END:
                    continue
                self.assertEqual(turn["phase"], "done", turn["error"])
                return turn
            return row

    def test_managed_engine_directory_chat_reconnect_and_remove(self):
        server = ThreadingHTTPServer(("127.0.0.1", 0), Endpoint)
        server.record = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        base = f"http://127.0.0.1:{server.server_port}/v1"
        row = self.source | {"baseURL": base}
        with self.process():
            self.send(dict(op="fetchModels", ticket=uid(), profile=row))
            directory = self.until("modelDirectory")["providerInfo"]
            self.assertEqual([item["id"] for item in directory["models"]], row["models"])
            self.send(self.config(row))
            self.assertIn(row["id"], [item["id"] for item in self.until("capabilities")["capabilities"]])
            self.send(dict(op="providers", provider=row["id"]))
            self.assertEqual(self.until("provider")["providerInfo"]["defaultModel"], row["models"][0])
            question = self.message()
            self.send(question)
            first = self.until("turn", question["jid"])
            self.assertEqual(first["model"], row["models"][0])
            self.assertIn("模拟回复2", str(first["blocks"]))
        with self.process(row):
            second = self.message(prompt="继续", model="org/demo:3")
            self.send(second)
            self.assertIn("模拟回复3", str(self.until("turn", second["jid"])["blocks"]))
            self.assertIn("模拟回复2", str(server.record[-1][2]["messages"]))
            self.assertEqual(server.record[-1][2]["model"], "org/demo:3")
            self.send(self.config())
            self.assertNotIn(row["id"], [item["id"] for item in self.until("capabilities")["capabilities"]])
        with self.process():
            self.assertEqual([event["turn"]["jid"] for event in self.public if event["kind"] == "turn"][-2:],
                             [question["jid"], second["jid"]])
        self.assertEqual([item[0] for item in server.record], ["/v1/models", "/v1/chat/completions", "/v1/chat/completions"])
        self.assertTrue(all(item[1] == "Bearer " + row["apiKey"] for item in server.record))
        for value in [base, row["apiKey"], "unused-service-secret", "builder"]:
            self.assertNotIn(value, str(self.public))
        for path in self.store.rglob("*"):
            if path.is_file():
                data = path.read_bytes()
                self.assertNotIn(row["apiKey"].encode(), data)
                self.assertNotIn(base.encode(), data)
