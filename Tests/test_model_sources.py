"""Managed process integration. LINY_TEST_ENGINE optionally selects a packaged MiniEngine."""
import contextlib
import json
import os
import queue
import shutil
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
from test_engine import FakeMini, Probe, init, result  # noqa: E402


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

    def test_star_notes_project_workflow_with_two_branches(self):
        """Run the bundled example through the actual HTTP adapter and engine process."""
        examples = BACKEND.parent / "examples"
        shutil.copytree(examples / "star-notes", self.project, dirs_exist_ok=True)
        original = (self.project / "navigation.js").read_bytes()
        manifest = self.project / ".liny/workflows/navigation.json"
        flow = {"id": manifest.stem, **json.loads(manifest.read_text(encoding="utf-8"))}
        skill = (self.project / ".liny/skills/restore/SKILL.md").read_text(encoding="utf-8")
        task = skill.split("\n---\n", 1)[1].strip()
        script = """
            import {createContestServer} from './contest.mjs';
            const s = createContestServer();
            s.listen(0,'127.0.0.1',()=>console.log(s.address().port));
        """
        with subprocess.Popen(["node", "--input-type=module", "-e", script], cwd=examples,
                              stdout=subprocess.PIPE, text=True) as server:
            try:
                port = int(server.stdout.readline())
                config = dict(self.source, baseURL=f"http://127.0.0.1:{port}/v1", apiKey="",
                              models=["notes-a", "notes-b"], stream=True, tools=True)
                with self.process(config):
                    source = self.message(model="notes-a", prompt="先讨论返回列表的问题。")
                    self.send(source)
                    self.until("turn", source["jid"])
                    ref = dict(kind="session", sid=self.sid, jid=source["jid"], title="列表状态")
                    for model, expected, count in [("notes-a", "failed", "2/3"), ("notes-b", "passed", "3/3")]:
                        job = self.message(sid=uid(), mode="edit", model=model, auto=False, sessionRefs=[ref],
                                           prompt="技能：restore（项目目录 .liny/skills/restore）\n\n" + task,
                                           projectWorkflows=[flow])
                        self.send(job)
                        result = self.until("turn", job["jid"])
                        self.assertEqual([f["path"] for f in result["files"]], ["navigation.js"], result["blocks"])
                        self.assertEqual(result["sessionRefs"][0]["jid"], source["jid"])
                        self.assertEqual(result["merge"], "preview")
                        [check] = result["verifications"]
                        self.assertEqual(check["workflowName"], flow["name"])
                        self.assertEqual(check["state"], expected, check["output"])
                        self.assertIn(count, check["output"])
                        self.assertEqual((self.project / "navigation.js").read_bytes(), original)
            finally:
                server.terminate()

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

    def test_replacing_custom_catalog_drops_old_probe_and_unsupported_requests(self):
        app = Probe(self.store, FakeMini())
        self.addCleanup(app.stop)
        app.runners = FakeMini()
        config = dict(enabled=["deepseek", "grok", self.source["id"]], deepseekKey="fake-ds")
        old = self.source | dict(tools=True, models=["old-model"])
        app.configure_agents(config | dict(customProviders=[old]))
        self.assertTrue(providers.supports_mcp(old["id"], "agent"))

        def replace_while_probing(profile):
            app.command(dict(op="configureAgents", customProviders=[self.source], **config))
            return dict(id=profile["id"], defaultModel=profile["models"][0])

        # Replace the same ID while the old directory query is in flight.
        with patch("custom_api.probe", side_effect=replace_while_probing):
            app.probe(old["id"])
        app.probe(self.source["id"])
        rows = [e["providerInfo"] for e in app.history if e["kind"] == "provider"]
        self.assertEqual([r["defaultModel"] for r in rows], [self.source["models"][0]])
        caps = next(e["capabilities"] for e in app.history if e["kind"] == "capabilities")
        current = next(row for row in caps if row["id"] == self.source["id"])
        self.assertEqual(current["modes"], ["ask"])
        self.assertFalse(current["mcp"] or current["tools"])
        image = dict(kind="image", name="fixture.png", path="unused.png", id=uid())
        for unsupported in (dict(mode="agent"), dict(effort="high"),
                            dict(provider="deepseek", effort="ultra"),
                            dict(provider="grok", attachments=[image])):
            with self.subTest(unsupported=unsupported), self.assertRaises(ValueError):
                app.command(self.message(**unsupported))
        self.assertFalse(app.turns or app.runners.attempts or app.transport.attempts)

    def test_cli_and_api_switch_restore_and_cancel(self):
        local, remote = OfflineLocal(), FakeMini()
        config = dict(enabled=["codex", "deepseek", self.source["id"]],
                      customProviders=[self.source], deepseekKey="fake-ds")

        def start():
            app = Probe(self.store, remote)
            self.addCleanup(app.stop)
            # Detached jobs survive a restart, in-memory credentials do not.
            local.deepseek_key, local.profiles = "", {}
            app.runners = local
            app.configure_agents(config)
            app.restore()
            return app

        def send(provider, text, *, model="", wait=True):
            row = self.message(provider=provider, prompt=text, model=model)
            app.command(row)
            if wait:
                app.idle()
                turn = app.turns[row["jid"]]
                self.assertEqual(turn["phase"], "done", turn["error"])
            return row["jid"]

        def cli(workspace, stage, message, options, emit, cancelled):
            native = options["native"] or uid()
            emit(init(native) | dict(model=options["model"]))
            emit(result(native, "客户端回复"))

        def reply(text):
            yield dict(choices=[dict(delta=dict(content=text), finish_reason="stop")])

        command = self.enterContext(patch.object(engine.provider_cli, "run", side_effect=cli))
        builtin = self.enterContext(patch.object(engine.deepseek, "_events", side_effect=lambda *_: reply("内置回复")))
        custom = self.enterContext(patch("custom_api_http.events", side_effect=lambda *_: reply("自定义回复")))
        app = start()
        first = [
            send("codex", "首问甲", model="fixture"),
            send("deepseek", "首问乙", model="fixture"),
            send(self.source["id"], "首问丙"),
        ]
        natives = [app.turns[jid]["native"] for jid in first]
        self.assertEqual(len(set(natives)), 3)
        for jid in first:
            options = local.jobs[jid]["options"]
            self.assertEqual((options["resume"], options["native"]), (False, ""))

        # The next API job sent init, but never committed a history checkpoint.
        stopped = self.message(prompt="已取消的请求")
        jid = stopped["jid"]
        local.hold_from[jid] = 1
        local.frames[jid].append(("running", 1, [init(jid)]))
        app.command(stopped)
        app.event(jid, "run", lambda t: bool(t["native"]))
        queued = send("codex", "切回甲", model="fixture", wait=False)
        app.stop()
        app = start()
        app.command(dict(op="cancel", jid=jid))
        app.idle()
        self.assertEqual(app.turns[jid]["phase"], "cancelled")
        self.assertEqual(app.turns[queued]["phase"], "done")
        resumed = [
            queued,
            send("deepseek", "切回乙", model="fixture"),
            send(self.source["id"], "切回丙", model=self.source["models"][1]),
        ]
        for job, native in zip(resumed, natives, strict=True):
            options = local.jobs[job]["options"]
            self.assertEqual((options["resume"], options["native"]), (True, native))
        self.assertEqual(local.attempts, [*first, jid, *resumed])
        self.assertEqual(local.cancellations, [jid])
        self.assertFalse(remote.attempts or remote.cancellations)
        self.assertEqual((command.call_count, builtin.call_count, custom.call_count), (2, 2, 2))
        self.assertEqual([call.args[0] for call in builtin.call_args_list], ["fake-ds"] * 2)
        self.assertEqual([call.args[0]["apiKey"] for call in custom.call_args_list], [self.source["apiKey"]] * 2)
        self.assertEqual([call.args[2]["model"] for call in custom.call_args_list], self.source["models"])
        self.assertNotIn("tools", custom.call_args.args[2])
        request = command.call_args.args[3]["request"]
        self.assertEqual(request["user"]["text"], "切回甲")
        self.assertNotIn("首问乙", str(command.call_args.args[2]))
        text = str(request["context"])
        self.assertNotIn("首问甲", text)
        for missing in ("首问乙", "内置回复", "首问丙", "自定义回复"):
            self.assertEqual(text.count(missing), 1, missing)
        for body, own in ((builtin.call_args.args[1], "首问乙"), (custom.call_args.args[2], "首问丙")):
            self.assertEqual(str(body["messages"]).count(own), 1)
            self.assertNotIn("已取消的请求", str(body))
        for secret in ("fake-ds", self.source["apiKey"], self.source["baseURL"]):
            self.assertNotIn(secret, repr((app.history, local.jobs)))


class OfflineLocal(FakeMini):
    """Use the real registry, API encoders and local history without spawning a worker."""

    def dispatch(self, jid, sid, base, message, options, *, profile=None):
        super().dispatch(jid, sid, base, message, options)
        if jid in self.hold_from:
            return
        workspace = base.parents[2] / "LocalSessions" / options["provider"] / sid / "workspace"
        workspace.mkdir(parents=True, exist_ok=True)
        events = []
        providers.run_local(workspace, base.parent, message, options, events.append,
                            lambda: False, key=self.deepseek_key, profile=profile)
        self.frames[jid].append(("ok", len(events), events))
