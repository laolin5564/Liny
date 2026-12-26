"""Exercise the detached DeepSeek worker with real pipes, files and no network."""

import http.client
import json
import os
import socket
import stat
import sys
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, uid
import consultation


FIRST = "把示例文件中的红色改为蓝色。"
INTERRUPTED = FIRST + "模拟修改后服务中断。"
UNAVAILABLE = "模拟未修改文件前服务中断。"
ANSWER = "已更新样例并核对文件。"
FOLLOW = "回顾刚刚的请求和回复。"
HOLD = "等待取消这轮请求。"
PRIVATE = "fixture-internal-reasoning"
INTRO = "我想了解这个项目。"
CONSULT = "问问 gpt，这个项目是干啥的"
GPT_ANSWER = "示例文件记录颜色。"
SYNTHESIS = "结合 ChatGPT 的分析，这是一个颜色样例。"


def _test_key(jid):
    return "fixture-key-" + jid


class OfflineConnection:
    """Only the HTTP edge is fake. Responses depend on actual tool results."""

    status = 200

    def __init__(self, host, **kwargs):
        assert host == "api.deepseek.com"

    def request(self, method, path, body, headers):
        work = Path.cwd()
        secret = _test_key(work.parent.name)
        assert headers["Authorization"] == "Bearer " + secret
        assert secret.encode() not in body
        assert method == "POST" and path == "/chat/completions"
        if (work / "events").exists():
            contents = (work / "events").read_bytes()
            assert secret.encode() not in contents and PRIVATE.encode() not in contents
        self.messages = json.loads(body)["messages"]
        visible = json.dumps(self.messages, ensure_ascii=False)
        if UNAVAILABLE in visible or (
            INTERRUPTED in visible and self.messages[-1]["role"] == "tool"
        ):
            self.status = 503

    def getheader(self, name):
        return "0" if name == "Retry-After" else None

    def getresponse(self):
        return self

    def __enter__(self):
        return self

    def __exit__(self, *args):
        pass

    def close(self):
        pass

    def __iter__(self):
        messages = self.messages
        visible = json.dumps(messages, ensure_ascii=False)
        if HOLD in visible:
            yield _packet({"content": "流已打开"})
            time.sleep(30)  # The worker must exit before another packet arrives.
        elif CONSULT in visible:
            assert INTRO in visible and GPT_ANSWER in messages[-1]["content"]
            yield _packet({"content": SYNTHESIS}, "stop")
        elif INTRO in visible:
            yield _packet({"content": "先看看示例。"}, "stop")
        elif FOLLOW in visible:
            assert FIRST in visible and ANSWER in visible
            assert PRIVATE not in visible
            yield _packet({"content": "已接续先前对话。"}, "stop")
        elif messages[-1]["role"] == "tool":
            assert not messages[-2]["content"].startswith("错误：")
            assert "退出码 0" in messages[-1]["content"]
            yield _packet({"content": ANSWER}, "stop")
        else:
            assert FIRST in visible
            calls = [
                (
                    "replace_text",
                    dict(path="示例.txt", old_text="红色", new_text="蓝色"),
                ),
                ("run_command", dict(command="grep -qx 蓝色 示例.txt")),
            ]
            delta = {
                "reasoning_content": PRIVATE,
                "tool_calls": [
                    dict(
                        index=i,
                        id=f"fixture-{i}",
                        type="function",
                        function=dict(name=name, arguments=json.dumps(args)),
                    )
                    for i, (name, args) in enumerate(calls)
                ],
            }
            yield _packet(delta, "tool_calls")
        yield b"data: [DONE]\n"


def _packet(delta, finish=None):
    row = {"choices": [{"delta": delta, "finish_reason": finish}]}
    return b"data: " + json.dumps(row).encode() + b"\n"


def _consult(workspace, stage, question, context, model, effort, cancelled):
    assert question == CONSULT and (model, effort) == ("gpt-fixture", "high")
    assert INTRO in context and "先看看示例。" in context
    assert (
        workspace.name == "workspace"
        and (workspace / "示例.txt").read_text() == "红色\n"
    )
    with (stage / "consult-calls").open("a") as log:
        log.write("asked\n")
    return "gpt-actual", GPT_ANSWER


def _worker():
    # Executed by the temporary entry point, before the real worker consumes stdin.
    work = Path.cwd()
    secret = _test_key(work.parent.name)
    assert stat.S_ISFIFO(os.fstat(sys.stdin.fileno()).st_mode)
    assert sys.stdin.buffer.peek() == secret.encode()
    assert secret not in repr(sys.orig_argv)
    assert secret not in repr(dict(os.environ)) and "DEEPSEEK_API_KEY" not in os.environ
    assert secret.encode() not in (work / "request").read_bytes()
    with (
        patch.object(socket.socket, "connect", side_effect=AssertionError("offline")),
        patch.object(socket, "getaddrinfo", side_effect=AssertionError("offline")),
        patch.object(http.client, "HTTPSConnection", OfflineConnection),
        patch.object(consultation, "ask_chatgpt", _consult),
        patch.object(engine.provider_cli, "run", side_effect=AssertionError("offline")),
    ):
        return engine.main()


class DeepSeekWorkerTests(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(TemporaryDirectory(prefix="离线 DeepSeek "))
        self.root = Path(folder).resolve()
        self.store = self.root / "记录"
        self.project = self.root / "项目"
        self.project.mkdir()
        self.file = self.project / "示例.txt"
        self.file.write_text("红色\n")
        self.sid = uid()
        self.mini = FakeMini()
        self.keys = []
        entry = self.root / "offline.py"
        entry.write_text(
            "import sys\n"
            f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})\n"
            "from test_deepseek_worker import _worker\n"
            "sys.exit(_worker())\n"
        )
        self.enterContext(
            patch.dict(os.environ, {"DEEPSEEK_API_KEY": "unused-fixture"})
        )
        self.enterContext(
            patch.object(
                http.client, "HTTPSConnection", side_effect=AssertionError("offline")
            )
        )
        self.launch = self.enterContext(
            patch.object(
                engine.localrun,
                "_worker_command",
                side_effect=lambda stage: [
                    sys.executable,
                    "-I",
                    "-B",
                    str(entry),
                    "--local-worker",
                    str(stage),
                ],
            )
        )
        self.start()

    def start(self):
        self.client = Probe(self.store, self.mini)
        self.addCleanup(self.client.stop)

    def send(self, prompt, mode="ask", **options):
        jid = uid()
        self.keys.append(_test_key(jid))
        enabled = ["deepseek", "codex"] if "consultModel" in options else ["deepseek"]
        self.client.command(
            dict(op="configureAgents", enabled=enabled, deepseekKey=self.keys[-1])
        )
        self.client.command(
            dict(
                op="send",
                provider="deepseek",
                project=str(self.project),
                sid=self.sid,
                jid=jid,
                prompt=prompt,
                mode=mode,
                auto=False,
                **options,
            )
        )
        return jid

    def finished(self, jid, phase="done"):
        self.client.idle()
        row = self.client.turns[jid]
        self.assertEqual(row["phase"], phase, row["error"])
        self.assertFalse(self.mini.attempts)
        self.assertFalse((self.store / "Runs" / jid / ".local").exists())
        self.assertEqual(self.launch.call_count, len(self.keys))
        for value in [*self.keys, PRIVATE]:
            self.assertNotIn(value, repr(self.client.history))
            for file in self.root.rglob("*"):
                if file.is_file():
                    self.assertNotIn(value.encode(), file.read_bytes(), file.name)
        return row

    def test_worker_edit_preview_merge_resume_after_restart_and_undo(self):
        jid = self.send(FIRST, "agent")
        task = self.finished(jid)
        self.assertEqual(task["merge"], "preview")
        self.assertEqual([f["path"] for f in task["files"]], [self.file.name])
        self.assertEqual(self.file.read_text(), "红色\n")
        self.assertEqual(
            [(b["name"], b["state"]) for b in task["blocks"] if b["kind"] == "tool"],
            [("Edit", "ok"), ("Bash", "ok")],
        )
        self.assertEqual(task["blocks"][-1]["body"], ANSWER)
        self.client.command(dict(op="apply", jid=jid))
        self.client.idle()
        self.assertEqual(self.file.read_text(), "蓝色\n")
        self.client.stop()
        self.start()
        self.client.restore()
        resumed = self.finished(self.send(FOLLOW))
        self.assertEqual(resumed["blocks"][-1]["body"], "已接续先前对话。")
        self.client.command(dict(op="undo", jid=jid))
        self.client.idle()
        self.assertEqual(self.file.read_text(), "红色\n")

    def test_failed_request_preserves_manual_preview_without_advancing_history(self):
        jid = self.send(INTERRUPTED, "agent")
        task = self.finished(jid)
        self.assertTrue(task["interrupted"])
        self.assertIn("自动重试", task["error"])
        self.assertEqual(task["merge"], "preview")
        self.assertEqual([row["path"] for row in task["files"]], [self.file.name])
        self.assertEqual(self.file.read_text(), "红色\n")
        names = [b["name"] for b in task["blocks"] if b["kind"] == "tool"]
        self.assertEqual(names.count("Edit"), 1)
        self.assertEqual(names.count("Bash"), 1)
        self.assertEqual(names.count("等待重试"), 3)
        session = self.store / "LocalSessions" / "deepseek" / self.sid
        self.assertFalse((session / (jid + ".json")).exists())
        self.client.stop()
        self.start()
        self.client.restore()
        self.assertTrue(self.finished(jid)["interrupted"])
        self.client.command(dict(op="apply", jid=jid))
        self.client.idle()
        self.assertEqual(self.file.read_text(), "蓝色\n")
        self.client.command(dict(op="undo", jid=jid))
        self.client.idle()
        self.assertEqual(self.file.read_text(), "红色\n")

    def test_exhaustion_before_any_edits_remains_a_failure(self):
        jid = self.send(UNAVAILABLE, "edit")
        task = self.finished(jid, "error")
        self.assertIn("自动重试", task["error"])
        self.assertFalse(task.get("interrupted"))
        self.assertFalse(task.get("files"))
        self.assertEqual(self.file.read_text(), "红色\n")

    def test_chatgpt_consultation_stays_in_deepseek_and_survives_restart_once(self):
        prior = self.finished(self.send(INTRO))
        jid = self.send(CONSULT, consultModel="gpt-fixture", consultEffort="high")
        task = self.finished(jid)
        self.assertEqual((task["provider"], task["sid"]), ("deepseek", self.sid))
        session = self.store / "LocalSessions" / "deepseek" / self.sid / (jid + ".json")
        self.assertEqual(json.loads(session.read_bytes())["previous"], prior["native"])
        [consult] = [b for b in task["blocks"] if b["kind"] == "consult"]
        self.assertEqual(
            (consult["state"], consult["body"], consult["name"], consult["detail"]),
            ("ok", CONSULT, "gpt-actual", GPT_ANSWER),
        )
        self.assertEqual(task["blocks"][-1]["body"], SYNTHESIS)
        self.client.stop()
        self.start()
        self.client.restore()
        self.assertEqual(self.finished(jid)["blocks"], task["blocks"])
        follow = dict(task, started=task["started"] + 1)
        settings = self.client.chatgpt_options(follow)
        self.assertTrue(settings["followUp"])
        self.assertIn(GPT_ANSWER, settings["context"])
        other = self.client.chatgpt_options(dict(follow, sid=uid()))
        self.assertFalse(other["followUp"])
        self.assertEqual(other["context"], "")
        calls = self.store / "Runs" / jid / "consult-calls"
        self.assertEqual(calls.read_text(), "asked\n")

    def test_cancel_while_detached_http_reader_is_silent(self):
        jid = self.send(HOLD)
        self.client.event(
            jid,
            "run",
            where=lambda row: any(b["body"] == "流已打开" for b in row["blocks"]),
        )
        self.client.command(dict(op="cancel", jid=jid))
        self.finished(jid, "cancelled")
        session = self.store / "LocalSessions" / "deepseek" / self.sid
        self.assertFalse((session / (jid + ".json")).exists())
        self.assertFalse((session / "workspace").exists())
        self.assertEqual(self.file.read_text(), "红色\n")


if __name__ == "__main__":
    unittest.main()
