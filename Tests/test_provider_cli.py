"""End-to-end local-provider tests. Only synthetic executables and data are used."""

from __future__ import annotations

import base64
import json
import os
import sys
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import frames
import localrun
import provider_cli as cli

FAKE = r'''
import json, os, signal, subprocess, sys, time, uuid
from pathlib import Path
exe = Path(sys.argv[0]).name
args = sys.argv[1:]
home = Path.home()
config = json.loads((home / "fixture").read_text())
assert not any(k in os.environ for k in (
    "OPENAI_API_KEY", "OPENAI_BASE_URL", "XAI_API_KEY", "GEMINI_API_KEY",
    "CODEX_API_KEY", "OPENAI_API_BASE", "CODEX_ACCESS_TOKEN", "GOOGLE_API_KEY",
    "GOOGLE_APPLICATION_CREDENTIALS", "ANTIGRAVITY_API_KEY", "GROK_API_KEY",
    "GROK_WS_URL", "OPENROUTER_API_KEY", "CODEX_CHATGPT_BASE_URL",
))
assert os.environ["HTTP_PROXY"] == "http://local.invalid"
assert os.environ["CODEX_HOME"] == config.get("expected_home", str(home / ".codex"))
print("not-saved: fake account and runtime diagnostics", file=sys.stderr)
if args == ["--version"]:
    print(exe + " 1.2.3")
    sys.exit()
if args == ["--help"] and exe == "grok":
    print("Commands:\n  login  Sign in\n  models  List models")
    sys.exit()
if args == ["login", "--help"] and exe == "agy":
    print("Flags:\n  --status  Check authentication")
    sys.exit()
if args == ["login", "--status"] and exe == "agy":
    print("Signed in as not-saved")
    sys.exit()
if args == ["app-server", "--listen", "stdio://"] and exe == "codex":
    req = json.loads(sys.stdin.readline())
    assert req["method"] == "initialize"
    print(json.dumps({"id": req["id"], "result": {}}), flush=True)
    assert json.loads(sys.stdin.readline())["method"] == "initialized"
    req = json.loads(sys.stdin.readline())
    assert req["method"] == "account/read" and req["params"] == {"refreshToken": False}
    account = {"type": "chatgpt", "planType": "pro", "email": "not-saved"}
    print(json.dumps({"id": req["id"], "result": {"account": account}}), flush=True)
    sys.exit()
if args == ["login", "status"] and not config.get("hang_login"):
    print(config.get("login", "Logged in using ChatGPT"), file=sys.stderr)
    sys.exit()
if args == ["debug", "models", "--bundled"]:
    print(json.dumps({"models":[{"slug":"gpt-fallback","visibility":"list"}]}))
    sys.exit()
if args == ["models"]:
    if exe == "agy":
        print(config.get("models", "claude-hidden\tClaude\n"
                         "gemini-demo-high\tGemini Demo (High)\n"
                         "gemini-other\tGemini Other\n"
                         "gemini-wrong\tClaude Test"))
    else:
        print(config.get("models", "Default model: grok-build\nAvailable models:\n"
                         "  * grok-build (default)\n    grok-special"))
    sys.exit()
if config.get("hang_login") or (Path.cwd().name == "hang"):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    sys.stdout.write('{"unfinished":')
    sys.stdout.flush()
    child = """import signal, time
from pathlib import Path
signal.signal(signal.SIGTERM, lambda *_: Path.home().joinpath("term").touch())
Path.home().joinpath("ready").touch()
time.sleep(7)
"""
    subprocess.Popen([sys.executable, "-c", child])
    time.sleep(7)
    sys.exit(1)
if exe == "codex":
    assert args[0] == "app-server" and "--stdio" in args
    assert os.getpid() == os.getpgrp()

    def receive(*methods):
        message = json.loads(sys.stdin.readline())
        assert message["method"] in methods
        return message

    def reply(request, **result):
        print(json.dumps({"id": request["id"], "result": result}), flush=True)

    init = receive("initialize")
    assert init["params"]["clientInfo"]["name"]
    reply(init, userAgent="test/1", codexHome=os.environ["CODEX_HOME"],
          platformFamily="unix", platformOs="macos")
    assert "id" not in receive("initialized")
    request = receive("thread/start", "thread/resume")
    params = request["params"]
    sid = config["sid"]
    assert Path(params["cwd"]).resolve() == Path.cwd()
    sandbox = {"type": "dangerFullAccess"}
    if params["sandbox"] == "workspace-write":
        sandbox = dict(type="workspaceWrite", writableRoots=[], networkAccess=False,
                       excludeTmpdirEnvVar=False, excludeSlashTmp=False)
    reply(request, thread={"id": sid, "turns": []}, model=params.get("model", "gpt-local"),
          modelProvider=params["modelProvider"], approvalPolicy=params["approvalPolicy"],
          approvalsReviewer=params["approvalsReviewer"], sandbox=sandbox,
          cwd=params["cwd"], reasoningEffort=None, activePermissionProfile=None)
    turn, material = receive("thread/inject_items", "turn/start"), []
    if turn["method"] == "thread/inject_items":
        assert turn["params"]["threadId"] == sid
        material = turn["params"]["items"]
        reply(turn)
        turn = receive("turn/start")
    inputs = turn["params"]["input"]
    assert turn["params"]["threadId"] == sid
    prompt = "\n".join(part["text"] for part in inputs if part["type"] == "text")
    assert "private-prompt" in prompt and "private-prompt" not in str(args)
    assert "role=worker" not in prompt
    paths = [Path(p["path"]) for p in inputs if p["type"] == "localImage"]
    for path in paths:
        assert path.is_absolute() and not path.is_relative_to(Path.cwd())
        assert path.stat().st_mode & 0o777 == 0o600
    record = dict(args=args, prompt=prompt, images=[p.read_bytes().hex() for p in paths],
                  workspace=str(Path.cwd()), method=request["method"], thread=params,
                  turn=turn["params"], material=material)
    (home / ("seen-" + Path.cwd().name)).write_text(json.dumps(record))
    if config.get("rpc_error"):
        print(json.dumps({"id": turn["id"],
                          "error": {"code": -32602, "message": "not-saved"}}), flush=True)
        sys.exit()
    reply(turn, turn=dict(id="turn_1", status="inProgress", items=[], error=None))
    for i, mid in enumerate(config.get("steers", [])):
        request = receive("turn/steer")
        params = request["params"]
        assert params["threadId"] == sid and params["expectedTurnId"] == "turn_1"
        assert params["clientUserMessageId"] == mid
        if i == 2:
            text, image, mention = params["input"]
            assert mention == {"type": "mention", "path": "docs/plan.md", "name": "plan.md"}
        else:
            text, image = params["input"]
        assert text == {"type": "text", "text": f"补充 {i}", "text_elements": []}
        path = Path(image["path"])
        assert image["type"] == "localImage" and not path.is_relative_to(Path.cwd())
        assert path.read_bytes() == b"\xff\xd8\xff" + bytes([i])
        if i == 0:
            print(json.dumps({"id": request["id"],
                              "error": {"code": -32602, "message": "not-saved"}}), flush=True)
        else:
            reply(request, turnId="another" if i == 1 else "turn_1")
        # Duplicate/stale replies must not acknowledge a different request.
        reply(request, turnId="turn_1")
    for event in config["events"]:
        print(json.dumps(event, ensure_ascii=False).replace("SESSION_ID", sid), flush=True)
    if config.get("linger"):
        # A real app-server continues reading requests after turn/completed.
        time.sleep(6)
    sys.exit(config.get("exit", 0))
if exe == "grok":
    source = Path(args[args.index("--prompt-file")+1])
    prompt = source.read_text()
    assert source.stat().st_mode & 0o777 == 0o600
    assert sys.stdin.read() == ""
else:
    prompt = sys.stdin.read()
if exe == "agy":
    msg = json.loads(prompt)
    assert msg["event"] == "user"
    prompt = msg["message"]["content"]
    assert "-p" not in args and "--disable-slash-commands" not in args
assert "private-prompt" in prompt and "private-prompt" not in str(args)
assert prompt.startswith("role=worker") == (not config.get("structured"))
assert os.getpid() == os.getpgrp()
images = [Path(args[i+1]).read_bytes().hex() for i,x in enumerate(args) if x == "--image"]
if "--add-dir" in args:
    shared = Path(args[args.index("--add-dir")+1])
    assert "read_file" in prompt and not (shared / "prompt").exists()
    assert not shared.is_relative_to(Path.cwd())
    for image in sorted(shared.iterdir()):
        assert image.suffix in (".png", ".jpg") and str(image) in prompt
        assert image.stat().st_mode & 0o777 == 0o600
        images.append(image.read_bytes().hex())
record = dict(args=args, images=images, prompt=prompt, workspace=str(Path.cwd()),
              reply_bytes=os.environ.get("GROK_MAX_MCP_OUTPUT_BYTES"))
(home / ("seen-" + Path.cwd().name)).write_text(json.dumps(record))
print("not-saved: unstructured banner")
sid = args[args.index("--session-id")+1] if "--session-id" in args else config["sid"]
events = config["events"]
for i, event in enumerate(events):
    data = json.dumps(event, ensure_ascii=False).replace("SESSION_ID", sid)
    if "--add-dir" in args:
        data = data.replace("SHARED", str(shared))
    print(data, flush=True, end="\n" if i != len(events)-1 else "")
sys.exit(config.get("exit", 0))
'''


def codex(status="completed"):
    def event(method, **params):
        if "turn" not in params:
            params["turnId"] = "turn_1"
        return dict(method=method, params=dict(threadId="SESSION_ID", **params))

    def completed(**item):
        return event("item/completed", item=item, completedAtMs=1010)

    usage = dict(
        inputTokens=77,
        cachedInputTokens=14,
        cacheWriteInputTokens=3,
        outputTokens=6,
        reasoningOutputTokens=2,
        totalTokens=83,
    )
    return [
        event("turn/started", turn=dict(id="turn_1", status="inProgress", items=[])),
        completed(type="reasoning", summary=[], content=["not-saved"], id="item_0"),
        event(
            "item/started",
            item=dict(
                type="commandExecution",
                id="item_1",
                command="ls -l",
                status="inProgress",
            ),
            startedAtMs=1000,
        ),
        completed(
            type="commandExecution",
            id="item_1",
            command="ls -l",
            exitCode=1,
            aggregatedOutput="文件不存在",
            status="failed",
        ),
        completed(
            type="fileChange",
            id="item_2",
            changes=[dict(kind={"type": "add"}, path="source.py", diff="not-saved")],
            status="completed",
        ),
        completed(
            type="mcpToolCall",
            id="item_3",
            server="fixture",
            tool="read_file",
            status="completed",
            arguments={"path": "source.py", "metadata": "not-saved"},
            result={
                "content": [
                    {"type": "text", "text": "visible"},
                    {"type": "image", "data": "not-saved"},
                ]
            },
        ),
        event("item/agentMessage/delta", itemId="item_4", delta="完成 "),
        event("item/agentMessage/delta", itemId="item_4", delta="📘"),
        completed(
            type="agentMessage", id="item_4", text="完成 📘", phase="final_answer"
        ),
        event("thread/tokenUsage/updated", tokenUsage=dict(last=usage, total=usage)),
        event(
            "turn/completed",
            turn=dict(
                id="turn_1",
                status=status,
                items=[],
                error={"message": "not-saved"} if status == "failed" else None,
            ),
        ),
    ]


def agy():
    def step(index, typ, state, **fields):
        return dict(
            event="step_update",
            step_update=dict(
                conversation_id="SESSION_ID",
                step_index=index,
                step_type=typ,
                state=state,
                **fields,
            ),
        )

    info = dict(
        name="read_file", parameters=dict(Path="src/test.py", metadata="not-saved")
    )
    return [
        dict(
            event="init",
            conversation_id="SESSION_ID",
            init=dict(model="gemini-demo-high", cwd="not-saved"),
        ),
        step(0, "user_input", "DONE", text_delta="not-saved"),
        step(1, "thinking", "DONE", text_delta="not-saved"),
        step(2, "tool", "ACTIVE", tool_name="read_file", tool_info=info),
        step(
            2,
            "tool",
            "DONE",
            tool_name="read_file",
            tool_info={**info, "output": "1 line"},
        ),
        step(3, "agent_response", "ACTIVE", text_delta="检查"),
        step(3, "agent_response", "DONE", text_delta="完成"),
        dict(
            event="result",
            result=dict(
                status="SUCCESS",
                conversation_id="SESSION_ID",
                response="检查完成\n",
                duration_seconds=2.375,
                num_turns=2,
                usage=dict(
                    input_tokens=5,
                    output_tokens=8,
                    cache_read_tokens=2,
                    thinking_tokens=3,
                ),
            ),
        ),
    ]


def grok(reason="EndTurn"):
    """As recorded from Grok 0.2.93, which reports neither its tools nor its usage."""
    return [
        dict(type="thought", data="not-saved"),
        dict(type="text", data="先看"),
        dict(type="text", data="文件。"),
        dict(type="thought", data="not-saved"),
        dict(type="text", data="\n"),
        dict(type="text", data="Grok "),
        dict(type="text", data="回复"),
        dict(type="auto_compact_completed", message="not-saved"),
        dict(type="end", stopReason=reason, sessionId="SESSION_ID", requestId="not-saved"),
    ]


def grok_messages():
    """Whole messages with their tools, in case a version reports them."""
    return [
        dict(
            type="system",
            subtype="init",
            session_id="SESSION_ID",
            model="grok-build",
            account="not-saved",
        ),
        dict(
            type="assistant",
            message=dict(
                role="assistant",
                content=[
                    dict(type="thinking", thinking="not-saved"),
                    dict(
                        type="tool_use",
                        id="tool_1",
                        name="bash",
                        input=dict(command="ls", other="not-saved"),
                    ),
                ],
            ),
        ),
        dict(
            type="user",
            message=dict(
                role="user",
                content=[dict(type="tool_result", tool_use_id="tool_1", content="ok")],
            ),
        ),
        dict(
            type="assistant",
            message=dict(
                role="assistant", content=[dict(type="text", text="Grok 回复")]
            ),
        ),
        dict(
            type="result",
            session_id="SESSION_ID",
            subtype="success",
            result="Grok 回复",
        ),
    ]


class ProviderTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(prefix="provider 模拟 ")
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()
        self.stage = self.home / "stage"
        self.workspace = self.home / "project"
        self.workspace.mkdir()
        self.stage.mkdir()
        self.bin = self.home / ".local/bin"
        self.bin.mkdir(parents=True)
        for provider in ("codex", "agy", "grok"):
            file = self.bin / provider
            file.write_text("#!" + sys.executable + "\n" + FAKE)
            file.chmod(0o700)
        env = patch.dict(
            os.environ,
            {
                "HOME": str(self.home),
                "CODEX_HOME": str(self.home / ".codex"),
                "OPENAI_API_KEY": "fake",
                "OPENAI_BASE_URL": "fake",
                "XAI_API_KEY": "fake",
                "GEMINI_API_KEY": "fake",
                "CODEX_API_KEY": "fake",
                "OPENAI_API_BASE": "fake",
                "CODEX_ACCESS_TOKEN": "fake",
                "GOOGLE_API_KEY": "fake",
                "GOOGLE_APPLICATION_CREDENTIALS": "fake",
                "ANTIGRAVITY_API_KEY": "fake",
                "GROK_API_KEY": "fake",
                "GROK_WS_URL": "fake",
                "OPENROUTER_API_KEY": "fake",
                "CODEX_CHATGPT_BASE_URL": "fake",
                "HTTP_PROXY": "http://local.invalid",
            },
        )
        env.start()
        self.addCleanup(env.stop)
        self.sid = str(uuid.uuid4())
        self.events = []
        self.message = dict(
            type="user",
            message=dict(
                role="user",
                content=[
                    dict(type="text", text="附上的文本文件 Demo.md\nsource"),
                    dict(type="text", text="/private-prompt 中文\nsecond line"),
                ],
            ),
        )
        self.config()

    def config(self, events=None, **kwargs):
        fixture = dict(sid=self.sid, events=events if events is not None else codex())
        fixture.update(kwargs)
        (self.home / "fixture").write_text(json.dumps(fixture))

    def invoke(
        self,
        provider="codex",
        *,
        workspace=None,
        stop=lambda: False,
        sink=None,
        **kwargs,
    ):
        options = dict(provider=provider, **kwargs)
        cli.run(
            workspace or self.workspace,
            self.stage,
            self.message,
            options,
            sink or self.events.append,
            stop,
        )

    def record(self):
        return json.loads((self.home / "seen-project").read_text())

    def reduced(self):
        self.assertEqual(self.events[0]["type"], "system")
        self.assertEqual(self.events[-1]["type"], "result")
        self.assertNotIn("not-saved", json.dumps(self.events))
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")
        for event in self.events:
            frames.reduce_frame(turn, event, self.stage)
        frames.finish_blocks(turn, True)
        self.assertEqual(list((self.stage / ".local/tmp").iterdir()), [])
        self.assertEqual(list(self.workspace.iterdir()), [])
        return turn

    def test_codex_fast_is_a_model_capability_separate_from_effort(self):
        for fields, supported in [
            (dict(service_tiers=[dict(id="priority", description="private")]), True),
            (dict(service_tiers=[dict(id="ultrafast"), None]), False),
            (dict(service_tiers=[], additional_speed_tiers=["fast"]), False),
            (dict(additional_speed_tiers=["fast"]), True),
            (dict(additional_speed_tiers=[]), False),
            (dict(service_tiers="priority"), None),
            ({}, None),
        ]:
            with self.subTest(fields=fields):
                row = dict(slug="demo", visibility="list", supported_reasoning_levels=["ultra"], **fields)
                model, = cli._codex_rows({"models": [row]})
                self.assertIs(model.get("supportsFast"), supported)
                self.assertEqual(model["efforts"], ["ultra"])
                self.assertNotIn("private", json.dumps(model))

    def test_probe_account_catalog_visibility_and_bundled_fallback(self):
        cached = self.home / ".codex/models_cache.json"
        cached.parent.mkdir()
        cached.write_text(
            json.dumps(
                dict(
                    ignored="not-saved",
                    models=[
                        dict(
                            slug="gpt-demo",
                            display_name="GPT Demo",
                            visibility="list",
                            supported_reasoning_levels=[
                                dict(effort="high"),
                                dict(effort="ultra"),
                            ],
                            base_instructions="not-saved",
                        ),
                        dict(slug="gpt-not-saved", visibility="hide"),
                    ],
                )
            )
        )
        report = cli.probe("codex")
        self.assertTrue(report["available"])
        self.assertEqual(report["authState"], "official")
        self.assertEqual(report["plan"], "Pro")
        self.assertEqual(report["version"], "1.2.3")
        self.assertEqual(
            report["models"],
            [
                dict(
                    id="gpt-demo", title="GPT Demo", alias="", efforts=["high", "ultra"]
                )
            ],
        )
        self.assertNotIn("not-saved", json.dumps(report))
        cached.write_text("{")
        self.assertEqual(cli.probe("codex")["models"][0]["id"], "gpt-fallback")

    def test_rejects_api_login_and_signed_out_grok_without_invocation(self):
        self.config(
            login="Logged in using an API key: not-saved",
            models="You are not authenticated.\n  * grok-build (default)",
        )
        for provider, label in [("codex", "ChatGPT"), ("grok", "oauth")]:
            report = cli.probe(provider)
            self.assertFalse(report["available"])
            self.assertIn(label, report["message"])
            self.assertNotIn("not-saved", json.dumps(report))
            with self.assertRaisesRegex(cli.PublicError, label):
                self.invoke(provider)
        self.assertEqual(self.events, [])
        self.assertFalse((self.home / "seen-project").exists())

    def test_unexpected_local_claude_selection_is_never_accepted(self):
        for provider in ("codex", "agy", "grok"):
            with self.assertRaisesRegex(cli.PublicError, "Claude Code"):
                self.invoke(provider, model="Claude-example")
        self.assertFalse((self.home / "seen-project").exists())
        events = agy()
        events[0]["init"]["model"] = "Claude Example"
        self.config(events)
        with self.assertRaisesRegex(cli.PublicError, "Claude Code"):
            self.invoke("agy")
        self.assertEqual(self.events, [])
        self.assertEqual(list((self.stage / ".local/tmp").iterdir()), [])

    def test_gemini_filter_and_refusal_to_fall_back_to_claude(self):
        report = cli.probe("agy")
        self.assertTrue(report["available"])
        self.assertEqual(report["authState"], "official")
        self.assertNotIn("not-saved", str(report))
        self.assertEqual(report["defaultModel"], "gemini-demo-high")
        self.assertEqual(
            [m["id"] for m in report["models"]], ["gemini-demo-high", "gemini-other"]
        )
        for name in (
            "Claude-Opus",
            "claude-demo",
            "gemini-claude-test",
            "gemini-wrong",
            "--model",
        ):
            with self.assertRaises(cli.PublicError):
                self.invoke("agy", model=name)
        self.config(models="claude-only\tClaude Only")
        self.assertFalse(cli.probe("agy")["available"])
        with self.assertRaises(cli.PublicError):
            self.invoke("agy")
        self.assertFalse((self.home / "seen-project").exists())

    def test_codex_images_private_stdin_resume_and_real_item_shapes(self):
        for mime, data in (
            ("image/png", b"\x89PNG\r\n\x1a\nfixture"),
            ("image/jpeg", b"\xff\xd8\xfffixture"),
        ):
            self.message["message"]["content"].append(
                dict(
                    type="image",
                    source=dict(
                        type="base64",
                        media_type=mime,
                        data=base64.b64encode(data).decode("ascii"),
                    ),
                )
            )
        self.invoke(
            native=self.sid, resume=True, model="gpt-demo", effort="high", mode="ask"
        )
        record = self.record()
        self.assertEqual(record["workspace"], str(self.workspace))
        self.assertIn("source", record["prompt"])
        self.assertNotIn("private-prompt", " ".join(record["args"]))
        self.assertEqual(len(record["images"]), 2)
        self.assertEqual(record["method"], "thread/resume")
        self.assertEqual(record["thread"]["threadId"], self.sid)
        self.assertEqual(record["thread"]["model"], "gpt-demo")
        self.assertEqual(record["thread"]["modelProvider"], "openai")
        self.assertEqual(record["thread"]["sandbox"], "danger-full-access")
        self.assertEqual(record["turn"]["effort"], "high")
        for part in record["turn"]["input"]:
            if part["type"] == "localImage":
                self.assertFalse(Path(part["path"]).exists())
        turn = self.reduced()
        self.assertEqual(turn["native"], self.sid)
        self.assertEqual(turn["liveModel"], "gpt-demo")
        bash, write, read, text = turn["blocks"]
        self.assertEqual(
            (bash["name"], bash["body"], bash["state"], bash["detail"]),
            ("Bash", "ls -l", "error", "文件不存在"),
        )
        self.assertEqual((write["name"], write["body"]), ("Write", "source.py"))
        self.assertEqual((read["name"], read["detail"]), ("Read", "visible"))
        self.assertEqual(text["body"], "完成 📘")
        self.assertEqual(
            [
                turn[k]
                for k in ("inputTokens", "outputTokens", "cachedTokens", "writeTokens")
            ],
            [77, 6, 14, 3],
        )

    def test_managed_home_reaches_login_and_turn_and_does_not_change_default(self):
        self.stage = self.home / "Runs" / uuid.uuid4().hex
        self.stage.mkdir(parents=True)
        for account in ("a"*32, "b"*32):
            path = self.home / "CodexAccounts" / account
            path.mkdir(parents=True)
            self.config(expected_home=str(path))
            self.invoke(codexAccount=account)
            self.assertEqual(self.record()["method"], "thread/start")
            self.assertEqual(os.environ["CODEX_HOME"], str(self.home / ".codex"))
        self.config()
        self.invoke()
        self.assertEqual(self.record()["method"], "thread/start")

    def test_codex_speed_override_is_scoped_to_new_turns(self):
        for fast, tier in ((True, "priority"), (False, "default"), (None, None)):
            for resume in (False, True):
                with self.subTest(fast=fast, resume=resume):
                    self.events.clear()
                    self.invoke(
                        model="gpt-demo", effort="ultra", native=self.sid if resume else "",
                        resume=resume, **({} if fast is None else dict(codexFast=fast)),
                    )
                    seen = self.record()
                    self.assertEqual(seen["method"], "thread/resume" if resume else "thread/start")
                    self.assertEqual(seen["turn"]["effort"], "ultra")
                    self.assertEqual(seen["turn"].get("serviceTierForTurn"), tier)
                    self.assertEqual("serviceTierForTurn" in seen["turn"], fast is not None)
                    self.assertNotIn("serviceTierForTurn", seen["thread"])
                    self.assertNotIn("serviceTier", seen["thread"])
                    self.assertNotIn("serviceTier", seen["turn"])
                    self.assertEqual(self.reduced()["native"], self.sid)

    def test_codex_access_is_explicit_on_start_and_resume_in_each_work_mode(self):
        policies = [
            ("full", "never", "user", "danger-full-access"),
            ("ask", "on-request", "user", "workspace-write"),
            ("auto", "on-request", "auto_review", "workspace-write"),
        ]
        for mode in ("agent", "ask", "edit"):
            for access, approval, reviewer, sandbox in policies:
                for resume in (False, True):
                    with self.subTest(mode=mode, access=access, resume=resume):
                        self.events.clear()
                        self.invoke(
                            mode=mode,
                            codexAccess=access,
                            resume=resume,
                            native=self.sid if resume else "",
                        )
                        record = self.record()
                        self.assertEqual(
                            record["method"],
                            "thread/resume" if resume else "thread/start",
                        )
                        thread = record["thread"]
                        self.assertEqual(
                            thread.get("threadId"), self.sid if resume else None
                        )
                        self.assertEqual(thread["approvalPolicy"], approval)
                        self.assertEqual(thread["approvalsReviewer"], reviewer)
                        self.assertEqual(thread["sandbox"], sandbox)
                        self.assertNotIn("--ignore-user-config", record["args"])
                        self.assertNotIn("--sandbox", record["args"])
                        self.assertNotIn("shell_tool", record["args"])
                        self.assertEqual(self.reduced()["native"], self.sid)

    def test_codex_finishes_at_turn_completion_without_waiting_for_server_exit(self):
        self.config(linger=True)
        started = time.monotonic()
        self.invoke()
        self.assertLess(time.monotonic() - started, 4)
        self.assertEqual(self.reduced()["blocks"][-1]["body"], "完成 📘")

    def test_versioned_cli_preserves_body_and_discovers_internal_tools(self):
        original = "  private-prompt 中文\n\n继续  "
        req = dict(version=1, user=dict(text=original, attachments=[]),
                   runtime=dict(instructions="仅处理测试", role="host", mode="agent"),
                   context=[], capabilities=dict(internal_tools=True))
        identity = dict(project_id="demo", session_id=self.sid, task_id="t", attempt_id="a", role="host")
        for provider, events in (("codex", codex()), ("agy", agy()), ("grok", grok())):
            with self.subTest(provider=provider):
                self.config(events, structured=True)
                self.invoke(provider, request=req, mode="agent", control_identity=identity)
                seen = self.record()
                self.assertEqual(seen["prompt"], original)
                self.assertNotIn("m.sock", seen["prompt"])
                if provider == "codex":
                    self.assertIn("仅处理测试", seen["thread"]["developerInstructions"])
                    self.assertTrue(any(arg.startswith("mcp_servers.liny=") for arg in seen["args"]))
                if provider == "grok":
                    self.assertIn("--rules", seen["args"])
        # Without this approval the first call to one of these tools ends the run.
        for mode in ("ask", "edit", "agent"):
            self.config(grok(), structured=True)
            self.invoke("grok", request=req, mode=mode, control_identity=identity)
            args = self.record()["args"]
            self.assertIn(("--allow", "MCPTool(liny__*)"), list(zip(args, args[1:])))

    def test_long_material_is_not_cut_by_the_cli(self):
        said = "首页用蓝底"
        context = [dict(source="conversation_history", kind="history_entry",
                        data=dict(role="user", text=said + "整理" * 20_000))]
        req = dict(version=1, user=dict(text="private-prompt", attachments=[]),
                   runtime=dict(instructions="仅处理测试", role="host", mode="agent"),
                   context=context, capabilities=dict(internal_tools=True))
        identity = dict(project_id="demo", session_id=self.sid, task_id="t", attempt_id="a", role="host")
        for provider, events in (("codex", codex()), ("grok", grok())):
            self.config(events, structured=True)
            self.invoke(provider, request=req, mode="agent", control_identity=identity)
            seen = self.record()
            self.assertEqual(seen["prompt"], "private-prompt")
            if provider == "codex":
                [message] = seen["material"]
                self.assertEqual(message["role"], "assistant")
                self.assertIn(context[0]["data"]["text"], message["content"][0]["text"])
            else:
                self.assertGreater(
                    int(seen["reply_bytes"]), len(json.dumps(context, ensure_ascii=False).encode())
                )
        # Turns without Liny's own tools keep the CLI's default.
        self.config(grok())
        self.invoke("grok", mode="agent")
        self.assertIsNone(self.record()["reply_bytes"])

    def test_raised_tool_result_limit_follows_the_round_and_stays_bounded(self):
        protocol = cli._protocol("grok")

        def limit(text):
            request = dict(context=[dict(source="user", kind="file", data=dict(text=text))])
            [(name, value)] = cli._reply_limit(protocol, "grok", "", request).items()
            self.assertEqual(name, "GROK_MAX_MCP_OUTPUT_BYTES")
            return int(value)

        self.assertEqual(limit("短"), 48_000)
        self.assertTrue(90_000 < limit("蓝" * 30_000) < 100_000)
        self.assertEqual(limit("x" * 5_000_000), cli.providers.reply_chars("grok") * 3)
        self.assertEqual(cli._reply_limit(cli._protocol("agy"), "agy", "", dict(context=[])), {})

    def test_codex_only_adds_liny_mcp_in_development_mode(self):
        with (
            patch.object(cli.mcp_hub, "services", return_value=[{"id": "example"}]),
            patch.object(cli.mcp_hub, "Session") as session,
        ):
            broker = session.return_value.__enter__.return_value
            broker.client.return_value = (sys.executable, ["dummy.py"])
            broker.hint.return_value = "Example tools"
            for mode in ("ask", "edit", "agent"):
                self.invoke(mode=mode)
                record = self.record()
                self.assertEqual("Example tools" in record["prompt"], mode == "agent")
                self.assertEqual(
                    any(a.startswith("mcp_servers.liny=") for a in record["args"]),
                    mode == "agent",
                )

    def test_codex_surfaces_protocol_failure_without_leaking_diagnostics(self):
        self.config(rpc_error=True)
        with self.assertRaises(cli.PublicError) as raised:
            self.invoke()
        self.assertNotIn("not-saved", str(raised.exception) + json.dumps(self.events))
        self.assertNotIn("result", [x["type"] for x in self.events])

    def test_unsupported_images_fail_explicitly_without_sending(self):
        self.message["message"]["content"].append(
            dict(
                type="image",
                source=dict(type="base64", media_type="image/png", data="???"),
            )
        )
        for provider in ("agy", "grok", "codex"):
            with self.assertRaisesRegex(cli.PublicError, "图片"):
                self.invoke(provider)
        self.assertFalse((self.home / "seen-project").exists())

    def test_agy_images_shared_separately_and_each_read_is_verified(self):
        payloads = [b"\x89PNG\r\n\x1a\nfixture", b"\xff\xd8\xfffixture"]
        for media, data in zip(("image/png", "image/jpeg"), payloads, strict=True):
            self.message["message"]["content"].append(
                dict(
                    type="image",
                    source=dict(
                        type="base64",
                        media_type=media,
                        data=base64.b64encode(data).decode("ascii"),
                    ),
                )
            )
        event = agy()
        reads = [
            dict(
                event="step_update",
                step_update=dict(
                    conversation_id="SESSION_ID",
                    step_index=10 + i,
                    state=state,
                    step_type="tool",
                    tool_name="read_file",
                    tool_info=dict(parameters={"Path": "SHARED/" + name})
                    if state == "ACTIVE"
                    else dict(output="image"),
                ),
            )
            for i, name in enumerate(("image-1.png", "image-2.jpg"))
            for state in ("ACTIVE", "DONE")
        ]
        self.config([event[0], *reads, *event[1:]])
        self.invoke("agy", mode="ask")
        record = self.record()
        sharing = Path(record["args"][record["args"].index("--add-dir") + 1])
        self.assertTrue(sharing.is_relative_to(self.stage / ".local/tmp"))
        self.assertFalse(sharing.exists())
        self.assertEqual(record["images"], [data.hex() for data in payloads])
        self.assertNotIn(str(sharing), json.dumps(self.events, ensure_ascii=False))
        turn = self.reduced()
        self.assertEqual(
            [b["body"] for b in turn["blocks"][:2]], ["image-1.png", "image-2.jpg"]
        )
        self.events.clear()
        reads[-1]["step_update"]["state"] = "FAILED"
        self.config([event[0], *reads, *event[1:]])
        with self.assertRaisesRegex(cli.PublicError, "1 张图片"):
            self.invoke("agy")
        self.assertNotIn("result", [e["type"] for e in self.events])
        self.assertEqual(list((self.stage / ".local/tmp").iterdir()), [])
        with self.assertRaisesRegex(cli.PublicError, "不支持图片"):
            self.invoke("grok")

    def test_edit_permissions_and_codex_model_from_local_config(self):
        for name, events in [("codex", codex()), ("agy", agy()), ("grok", grok())]:
            with self.subTest(provider=name):
                self.events.clear()
                self.config(events)
                self.invoke(name, mode="edit")
                record = self.record()
                args = record["args"]
                if name != "codex":
                    self.assertIn("不运行终端命令", record["prompt"])
                if name == "codex":
                    self.assertNotIn("不运行终端命令", record["prompt"])
                    self.assertNotIn("shell_tool", args)
                    self.assertNotIn("model", record["thread"])
                    self.assertEqual(self.reduced()["liveModel"], "gpt-local")
                elif name == "agy":
                    self.assertEqual(args[args.index("--mode") + 1], "accept-edits")
                    settings = json.loads(args[args.index("--settings") + 1])
                    self.assertEqual(settings["permissions"]["deny"], ["command(*)"])
                else:
                    # Grok ignores its own permission modes. The names are its internal
                    # ones, and an unknown name keeps it from starting at all.
                    look = "read_file,list_dir,grep"
                    self.assertEqual(args[args.index("--tools") + 1], look + ",search_replace")
                    self.assertEqual(args[args.index("--allow") + 1], "Edit")
                    self.invoke(name, mode="ask")
                    args = self.record()["args"]
                    self.assertEqual(args[args.index("--tools") + 1], look)
                    self.assertNotIn("--allow", args)
                self.events.clear()
                self.invoke(name, mode="agent")
                args = self.record()["args"]
                self.assertNotIn("shell_tool", args)
                self.assertNotIn("--settings", args)
                self.assertNotIn("--tools", args)

    def test_codex_steers_persist_in_order_and_only_native_acceptance_confirms(self):
        runner = localrun.LocalRunner(self.home)
        jid, sid = uuid.uuid4().hex, uuid.uuid4().hex
        stage = self.home / "Runs" / jid
        base = stage / "base"
        base.mkdir(parents=True)
        mids = [uuid.uuid4().hex for _ in range(3)]
        self.config(steers=mids)
        runner.dispatch(
            jid, sid, base, self.message, dict(provider="codex", mode="ask")
        )
        self.addCleanup(runner.cancel, jid)
        until = time.monotonic() + 8
        for i, mid in enumerate(mids):
            if i == 1:  # New input after the detached worker is already streaming.
                while not any(f["type"] == "steer_ack" for f in runner.poll(jid, 0)[2]):
                    self.assertLess(time.monotonic(), until)
                    time.sleep(0.02)
            source = dict(
                type="base64",
                media_type="image/jpeg",
                data=base64.b64encode(b"\xff\xd8\xff" + bytes([i])).decode(),
            )
            message = dict(
                message=dict(
                    content=[
                        dict(type="image", source=source),
                        dict(type="text", text=f"补充 {i}"),
                    ]
                )
            )
            if i == 2:
                message.update(version=1, user=dict(text=f"补充 {i}", attachments=[
                    dict(kind="image", inline=True), dict(kind="reference", path="docs/plan.md")]))
                message["message"]["content"].insert(0, dict(type="text", text="项目中的文件或文件夹：docs/plan.md"))
            self.assertTrue(runner.steer(jid, mid, message))
            runner = localrun.LocalRunner(self.home)
            if i < 2:
                self.assertTrue(runner.steer(jid, mid, self.message))
        while True:
            state, offset, batch = runner.poll(jid, 0)
            if state not in {"starting", "running"}:
                break
            self.assertLess(time.monotonic(), until)
            time.sleep(0.02)
        self.assertEqual(state, "ok", batch[-1:])
        self.assertEqual(
            [f for f in batch if f["type"] == "steer_ack"],
            [
                dict(type="steer_ack", id=mid, accepted=i == 2)
                for i, mid in enumerate(mids)
            ],
        )
        self.assertEqual(batch[-1]["type"], "result")
        self.assertNotIn("补充", json.dumps(batch, ensure_ascii=False))
        self.assertNotIn("not-saved", json.dumps(batch))
        self.assertFalse(runner.steer(jid, uuid.uuid4().hex, self.message))
        self.assertEqual(runner.poll(jid, offset), ("ok", offset, []))
        runner.cleanup(jid)
        self.assertFalse((stage / ".local").exists())

    def test_detached_local_runner_and_cli_use_only_isolated_working_copy(self):
        runner = localrun.LocalRunner(self.home)
        for provider, events in [("codex", codex()), ("agy", agy()), ("grok", grok())]:
            with self.subTest(provider=provider):
                jid, sid = uuid.uuid4().hex, uuid.uuid4().hex
                stage = self.home / "Runs" / jid
                base = stage / "base"
                base.mkdir(parents=True)
                (base / "project.txt").write_text("current snapshot")
                self.config(events)
                opts = dict(
                    provider=provider,
                    mode="agent",
                    model="",
                    effort="",
                    native="",
                    resume=False,
                )
                runner.dispatch(jid, sid, base, self.message, opts)
                until = time.monotonic() + 8
                offset = 0
                observed = []
                while True:
                    status, offset, batch = runner.poll(jid, offset)
                    observed.extend(batch)
                    if status not in {"running", "starting"}:
                        break
                    if time.monotonic() >= until:
                        runner.cancel(jid)
                        self.fail("local mock did not finish")
                    time.sleep(0.02)
                self.assertEqual(status, "ok", observed[-1:])
                self.assertEqual(observed[0]["type"], "system")
                self.assertEqual(observed[-1]["type"], "result")
                self.assertNotIn("not-saved", json.dumps(observed))
                self.assertNotIn("private-prompt", json.dumps(observed))
                dest = stage / "result"
                runner.download(jid, dest)
                self.assertEqual(list(dest.iterdir()), [dest / "project.txt"])
                self.assertEqual((dest / "project.txt").read_text(), "current snapshot")
                runner.cleanup(jid)
                self.assertFalse((stage / ".local").exists())

    def test_agy_streaming_text_and_tools_resume_without_duplicate_result(self):
        self.config(agy())
        self.invoke("agy", native=self.sid, resume=True, mode="ask", effort="none")
        args = self.record()["args"]
        self.assertEqual(args[args.index("--conversation") + 1], self.sid)
        self.assertEqual(args[args.index("--mode") + 1], "plan")
        self.assertEqual(args[args.index("--model") + 1], "gemini-demo-high")
        self.assertEqual(args.count("stream-json"), 2)
        self.assertNotIn("--disable-slash-commands", args)
        turn = self.reduced()
        tool, text = turn["blocks"]
        self.assertEqual(
            (tool["name"], tool["body"], tool["detail"]),
            ("Read", "src/test.py", "1 line"),
        )
        self.assertEqual(text["body"], "检查完成")
        self.assertEqual(
            (turn["steps"], turn["duration"], turn["cachedTokens"]), (2, 2375, 2)
        )

    def test_grok_mock_prompt_file_native_id_and_resume(self):
        self.config(grok())
        self.assertEqual(
            [i["id"] for i in cli.probe("grok")["models"]],
            ["grok-build", "grok-special"],
        )
        self.invoke("grok", mode="agent", model="grok-build")
        args = self.record()["args"]
        self.assertIn("--no-subagents", args)
        self.assertFalse(Path(args[args.index("--prompt-file") + 1]).exists())
        turn = self.reduced()
        self.assertEqual(args[args.index("--session-id") + 1], turn["native"])
        # New reasoning starts a new message. The reasoning itself is never shown.
        self.assertEqual([b["body"] for b in turn["blocks"]], ["先看文件。", "Grok 回复"])
        self.events.clear()
        self.config(grok(), sid=turn["native"])
        self.invoke("grok", native=turn["native"], resume=True)
        args = self.record()["args"]
        self.assertEqual(args[args.index("--resume") + 1], turn["native"])
        self.assertNotIn("--session-id", args)
        self.reduced()

    def test_no_success_from_partial_or_failed_cli(self):
        cases = [
            ("codex", codex()[:-1], 0),
            ("codex", codex()[:-1], 1),
            ("codex", [codex()[0], codex()[-1]], 0),
            ("codex", codex("failed"), 0),
            ("codex", codex("interrupted"), 0),
            (
                "agy",
                agy()[:-1]
                + [
                    dict(
                        event="result",
                        result=dict(status="FAILED", response="not-saved"),
                    )
                ],
                0,
            ),
            ("grok", grok()[:-1], 0),
            ("grok", grok("MaxTokens"), 0),
            ("grok", grok()[:-1] + [dict(type="error", message="not-saved")], 1),
            ("grok", [grok()[0], grok()[-1]], 0),
            (
                "grok",
                grok_messages()[:-1] + [dict(type="result", is_error=True, result="not-saved")],
                0,
            ),
        ]
        for provider, events, code in cases:
            with self.subTest(provider=provider, code=code):
                self.events.clear()
                self.config(events, exit=code)
                with self.assertRaises(cli.PublicError) as raised:
                    self.invoke(provider)
                self.assertNotIn(
                    "not-saved", str(raised.exception) + json.dumps(self.events)
                )
                self.assertNotIn("result", [x["type"] for x in self.events])

    def test_grok_that_needs_an_approval_says_so_instead_of_passing_off_half_a_reply(self):
        for reason in ("Cancelled", "cancelled"):
            self.events.clear()
            self.config(grok(reason))
            with self.assertRaisesRegex(cli.PublicError, "需要确认的操作"):
                self.invoke("grok")
            self.assertNotIn("result", [x["type"] for x in self.events])

    def test_resume_rejects_unavailable_or_mismatched_native(self):
        for native in ("", "--last", str(uuid.uuid4())):
            with self.assertRaises(cli.PublicError):
                self.invoke(native=native, resume=True)
        self.assertEqual(self.events, [])
        self.config([*grok()[:-1], dict(grok()[-1], sessionId=str(uuid.uuid4()))])
        with self.assertRaisesRegex(cli.PublicError, "会话编号"):
            self.invoke("grok", native=self.sid, resume=True)
        self.assertNotIn("result", [x["type"] for x in self.events])

    def test_cancel_before_spawn(self):
        self.invoke(stop=lambda: True)
        self.assertEqual(self.events, [])
        self.assertEqual(list(self.stage.iterdir()), [])

    def test_cancel_stalled_login_check_terminates_group(self):
        self.config(hang_login=True)
        started = time.monotonic()
        self.invoke(stop=(self.home / "ready").exists)
        self.assertLess(time.monotonic() - started, 4)
        self.assertTrue((self.home / "term").exists())
        self.assertFalse((self.home / "seen-project").exists())
        self.assertEqual(self.events, [])

    def test_cancel_partial_line_and_descendants_leaves_parallel_run_untouched(self):
        hang = self.home / "hang"
        hang.mkdir()
        discarded = []
        with ThreadPoolExecutor(max_workers=2) as pool:
            job = pool.submit(
                self.invoke,
                workspace=hang,
                stop=(self.home / "cancel").exists,
                sink=discarded.append,
            )
            try:
                until = time.monotonic() + 3
                while not (self.home / "ready").exists() and time.monotonic() < until:
                    time.sleep(0.01)
                self.assertTrue((self.home / "ready").exists())
                pool.submit(self.invoke).result(timeout=4)
            finally:
                (self.home / "cancel").touch()
            job.result(timeout=3)
        self.assertTrue((self.home / "term").exists())
        self.assertEqual(discarded, [])
        self.assertEqual(self.reduced()["blocks"][-1]["body"], "完成 📘")


class ProviderStreamTests(unittest.TestCase):
    def test_grok_anonymous_rows_do_not_collide_with_explicit_message_ids(self):
        cases = (
            ([("msg-1", "甲"), (None, "乙"), (None, "丙"), ("msg-1", "甲丁")], ["甲丁", "乙", "丙"]),
            ([(None, "甲"), ("msg-0", "乙"), ("msg-0", "乙丙")], ["甲", "乙丙"]),
        )
        for rows, expected in cases:
            events = []
            stream = cli.Stream("grok", "demo", "", events.append)
            for key, body in rows:
                stream._grok(dict(type="assistant", message=dict(id=key, content=body)))
            turn = dict(blocks=[], _seq=0, _mid="m0", native="")
            for row in frames.coalesce_deltas(events):
                frames.reduce_frame(turn, row)
            self.assertEqual([item["body"] for item in turn["blocks"]], expected)

    def test_grok_cumulative_journal_writes_each_character_once(self):
        events = []
        stream = cli.Stream("grok", "demo", "", events.append, prefix="resume-1-")
        sid = str(uuid.uuid4())
        stream._init(sid)
        answer = ""
        parts = [f"第{i:04}段 中文+ABC🌱 " for i in range(256)]
        for part in parts:
            answer += part
            row = dict(type="assistant", message=dict(id="a", content=answer))
            stream.line(json.dumps(row))
        stream._grok(dict(
            type="result", session_id=sid, result=answer, duration_ms=1000,
            usage=dict(input_tokens=17, output_tokens=31, cache_read_input_tokens=9),
        ))
        stream.finish(0)
        journal = [json.loads(localrun._encode(row)) for row in events]
        self.assertEqual(len(journal), len(parts) + 2)
        self.assertEqual(journal[1]["message"]["content"], [dict(type="text", text=parts[0])])
        self.assertTrue(all(row["type"] == "stream_event" for row in journal[2:-1]))
        self.assertEqual(
            [row["event"]["delta"]["text"] for row in journal[2:-1]], parts[1:]
        )
        self.assertEqual(journal[-1]["result"], "")
        for batch in (1, 16, len(journal)):
            turn = dict(blocks=[], _seq=0, _mid="m0", native="")
            for start in range(0, len(journal), batch):
                for row in frames.coalesce_deltas(journal[start : start + batch]):
                    frames.reduce_frame(turn, row)
                # A restarted reader has only its saved turn and the unread tail.
                turn = json.loads(json.dumps(turn))
                if start + batch > 1:
                    (block,) = turn["blocks"]
                    self.assertEqual(block["id"], "resume-1-a/0")
                    self.assertEqual(block["body"], "".join(parts[: start + batch - 1]))
            self.assertEqual((turn["native"], turn["liveModel"]), (sid, "demo"))
            self.assertEqual(
                (turn["inputTokens"], turn["outputTokens"], turn["cachedTokens"]),
                (17, 31, 9),
            )

    def test_grok_overwrites_switches_tools_and_interrupted_replay(self):
        events = []
        stream = cli.Stream("grok", "demo", "", events.append)
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")

        def snapshot(key, text, expected, *blocks):
            start = len(events)
            content = [dict(type="text", text=text), *blocks]
            message = dict(id=key, role="assistant", content=content)
            stream._grok(dict(type="message", message=message))
            rows = events[start:]
            self.assertEqual([row["type"] for row in rows], expected)
            for row in rows:
                frames.reduce_frame(turn, row)
            self.assertEqual(
                {b["id"]: b["body"] for b in turn["blocks"] if b["kind"] == "text"},
                {key + "/0": value for key, value in stream.texts.items()},
            )

        snapshot("a", "哈", ["assistant"])
        snapshot("a", "哈", [])
        snapshot("a", "哈哈", ["stream_event"])
        snapshot("a", "哈", ["assistant"])
        snapshot("a", "改", ["assistant"])
        snapshot("b", "改", ["assistant"])
        snapshot("a", "改写", ["assistant"])
        snapshot("a", "改写\n", ["stream_event"])
        tool = dict(type="tool_use", id="t", name="bash", input=dict(command="demo"))
        snapshot("a", "改写\n了", ["stream_event", "assistant"], tool)
        snapshot("a", "改写\n了。", ["assistant"], tool)
        turn["blocks"].append(frames.block("s", "steer", "继续"))
        snapshot("a", "改写\n了。🌱", ["stream_event"])
        with self.assertRaises(cli.PublicError):
            stream.finish(1)
        self.assertNotIn("result", [e["type"] for e in events])
        frames.finish_blocks(turn, False)
        self.assertEqual([b["id"] for b in turn["blocks"]], ["a/0", "b/0", "t", "s"])
        self.assertEqual([b["body"] for b in turn["blocks"][:2]], ["改写\n了。🌱", "改"])
        self.assertEqual(turn["blocks"][2]["state"], "stopped")

    def test_cli_failure_clean_before_worker_log_without_rewriting_success(self):
        events = []
        stream = cli.Stream("codex", "demo", "", events.append)
        marker = "synthetic_example_012345"
        plain = "Authorization: Bearer " + marker
        stream._tool("a", "Bash", {})
        stream._output("a", plain, True)
        self.assertNotIn(marker, json.dumps(events))
        stream._tool("b", "Read", {})
        stream._output("b", plain, False)
        self.assertEqual(events[-1]["message"]["content"][0]["content"], plain)

    def test_late_tool_name_restores_output_without_reopening_call(self):
        events = []
        stream = cli.Stream("grok", "", "", events.append)
        stream._output("a", "early output")
        stream._tool("a", None, {})
        self.assertFalse(stream.in_flight)
        stream._tool("a", "bash", {"command": "demo"})
        stream._output("a", "early output")
        self.assertFalse(stream.in_flight)
        self.assertFalse(stream.pending_outputs)
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")
        for event in events:
            frames.reduce_frame(turn, event)
        (tool,) = turn["blocks"]
        self.assertEqual(
            (tool["name"], tool["state"], tool["detail"]),
            ("Bash", "ok", "early output"),
        )

    def test_out_of_range_counters_cannot_abort_the_final_response(self):
        events = []
        stream = cli.Stream("agy", "", "", events.append)
        stream._complete(
            dict(
                duration_seconds=1e308,
                usage=dict(input_tokens=float("inf"), output_tokens=2**64),
            ),
            "已完成",
        )
        self.assertEqual(stream.texts, {"answer": "已完成"})
        self.assertEqual(stream.result["usage"]["input_tokens"], 0)
        self.assertEqual(stream.result["usage"]["output_tokens"], 0)

    def test_grok_early_result_and_replayed_use_do_not_leave_a_busy_tool(self):
        events = []
        stream = cli.Stream("grok", "", "", events.append, prefix="next-")
        _, call, result, _, _ = grok_messages()
        for frame in (result, call, call, result):
            stream.line(json.dumps(frame))
        self.assertEqual([e["type"] for e in events], ["assistant", "user"])
        # A later summary can add a description, but must preserve the
        # original command, terminal state and output.
        summary = dict(
            type="tool_call", id="tool_1", name="bash", input=dict(description="list")
        )
        stream.line(json.dumps(summary))
        self.assertFalse(stream.in_flight)
        self.assertNotIn("not-saved", json.dumps(events))
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")
        for event in events:
            frames.reduce_frame(turn, event)
        (tool,) = turn["blocks"]
        self.assertEqual(
            (tool["id"], tool["body"], tool["state"], tool["detail"]),
            ("next-tool_1", "ls", "ok", "ok"),
        )

    def test_replayed_tool_status_preserves_failure_and_late_detail(self):
        events = []
        stream = cli.Stream("grok", "", "", events.append)
        stream._tool("a", "bash", {"command": "demo"})
        stream._output("a", "")
        stream._output("a", "", True)
        stream._output("a", "fail", True)
        stream._output("a", "failed", True)
        stream._output("a", "ok")
        stream._output("a", "", True)
        block = events[-1]["message"]["content"][0]
        self.assertTrue(block["is_error"])
        self.assertEqual(block["content"], "failed")

    def test_codex_late_delta_cannot_extend_a_completed_message(self):
        events = []
        stream = cli.Stream("codex", "", "", events.append)
        stream._delta("a", "哈")
        stream._delta("a", "哈")
        stream.codex_item(dict(type="agentMessage", id="a", text="哈哈"), True)
        stream._delta("b", "下")
        stream._delta("a", "哈")
        stream._delta("b", "文")
        self.assertEqual(stream.texts, {"a": "哈哈", "b": "下文"})
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")
        for event in events:
            frames.reduce_frame(turn, event)
        self.assertEqual([b["body"] for b in turn["blocks"]], ["哈哈", "下文"])


class ProviderFinalizationTests(unittest.TestCase):
    def test_late_agy_model_updates_existing_session_only_once(self):
        events = []
        sid = str(uuid.uuid4())
        stream = cli.Stream("agy", "requested", "", events.append)
        stream.line(json.dumps(dict(
            event="step_update",
            step_update=dict(conversation_id=sid, step_type="user_input", state="DONE"),
        )))
        for model in ("reported", "reported", "", "invalid label"):
            stream.line(json.dumps(dict(event="init", conversation_id=sid, init=dict(model=model))))
        with self.assertRaises(cli.PublicError):
            stream._init(str(uuid.uuid4()), "wrong-session")
        with self.assertRaises(cli.PublicError):
            stream._init(sid, "claude-test")
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")
        for event in events:
            frames.reduce_frame(turn, event)
        self.assertEqual([e["model"] for e in events], ["requested", "reported"])
        self.assertEqual((turn["native"], turn["liveModel"]), (sid, "reported"))

    def test_single_agy_response_rewrites_in_place_and_ignores_late_delta(self):
        events = []
        stream = cli.Stream("agy", "demo", "", events.append, prefix="resume-2-")
        stream._init(str(uuid.uuid4()))
        step = dict(step_type="agent_response", step_index=2)
        for delta in ("正确日期", " 4 月 1 日"):
            stream._agy(dict(event="step_update", step_update=dict(step, text_delta=delta)))
        result = dict(status="SUCCESS", response="正确日期 4 月 2 日")
        stream._agy(dict(event="result", result=result))
        stream._agy(dict(event="step_update", step_update=dict(step, text_delta="迟到")))
        stream.finish(0)
        turn = dict(blocks=[], _seq=0, _mid="m0", native="")
        for event in events:
            frames.reduce_frame(turn, event)
        self.assertEqual(stream.texts, {"step-2": "正确日期 4 月 2 日"})
        self.assertEqual(
            [(b["id"], b["body"]) for b in turn["blocks"]],
            [("resume-2-step-2/0", "正确日期 4 月 2 日")],
        )

    def test_agy_separate_progress_and_summary_keep_tool_order(self):
        progress = dict(step_index=1, step_type="agent_response", text_delta="检查")
        tool = dict(
            step_index=2, step_type="tool", state="DONE", tool_name="bash",
            tool_info=dict(parameters=dict(command="demo"), output="ok"),
        )
        later = dict(step_index=3, step_type="agent_response", text_delta="完成")
        for steps, summary, expected in (
            ([progress, tool], "摘要", ["检查", "demo", "摘要"]),
            ([progress, dict(later, text_delta="")], "摘要", ["检查", "摘要"]),
            ([progress, tool, later], "摘要", ["检查", "demo", "完成", "摘要"]),
            ([progress, tool, later], "检查\n完成\n", ["检查", "demo", "完成"]),
        ):
            with self.subTest(steps=len(steps), summary=summary):
                turn = dict(blocks=[], _seq=0, _mid="m0", native="")
                stream = cli.Stream("agy", "demo", "", lambda event: frames.reduce_frame(turn, event))
                stream._init(str(uuid.uuid4()))
                for step in steps:
                    stream._agy(dict(event="step_update", step_update=step))
                stream._agy(dict(event="result", result=dict(status="SUCCESS", response=summary)))
                stream.finish(0)
                self.assertEqual([b["body"] for b in turn["blocks"]], expected)
                if tool in steps:
                    self.assertEqual(turn["blocks"][1]["detail"], "ok")

    def test_invalid_optional_usage_preserves_valid_aliases_and_final_reply(self):
        for invalid in (None, True, -2, "unknown", 2**64, 1.5, ["invalid"]):
            with self.subTest(invalid=invalid):
                events = []
                stream = cli.Stream("agy", "demo", "", events.append)
                stream._init(str(uuid.uuid4()))
                stream._complete(dict(usage=dict(
                    input_tokens=invalid, output_tokens=4,
                    cache_read_input_tokens=invalid, cached_input_tokens=5,
                    cache_creation_input_tokens=invalid, cache_write_input_tokens=3,
                )), "正常回复")
                stream.finish(0)
                self.assertEqual(stream.texts, {"answer": "正常回复"})
                self.assertEqual(events[-1]["type"], "result")
                self.assertEqual(events[-1]["usage"], dict(
                    input_tokens=0, output_tokens=4,
                    cache_read_input_tokens=5, cache_creation_input_tokens=3,
                ))


if __name__ == "__main__":
    unittest.main()
