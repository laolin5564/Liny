"""M2 automatic model fallback with simulated providers and temporary folders.

Run with `python3 -m unittest discover -s Tests -p 'test_model_fallback.py'`.
No real credentials, CLIs or network services are used.
"""

from __future__ import annotations

import json
import shutil
import sys
import threading
import time
import unittest
import uuid
from collections import deque
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import engine
import model_fallback
import provider_registry as providers
from provider_registry import MODES, Provider, register
from unittest import mock


def uid():
    return uuid.uuid4().hex


def init(sid, model="sim"):
    return {
        "type": "system",
        "subtype": "init",
        "session_id": str(uuid.UUID(hex=sid)),
        "model": model,
        "tools": [],
        "permissionMode": "default",
    }


def result(sid, text):
    return {
        "type": "result",
        "subtype": "success",
        "session_id": str(uuid.UUID(hex=sid)),
        "is_error": False,
        "result": text,
        "duration_ms": 42,
        "num_turns": 1,
    }


def failed_result(sid, text):
    return {
        "type": "result",
        "subtype": "error",
        "session_id": str(uuid.UUID(hex=sid)),
        "is_error": True,
        "result": text,
        "duration_ms": 42,
        "num_turns": 1,
    }


def stream(kind, **fields):
    return {"type": "stream_event", "event": {"type": kind, **fields}}


def partial_text(sid, text, mid="m-partial"):
    return [
        init(sid),
        stream("message_start", message={"id": mid, "role": "assistant", "content": []}),
        stream("content_block_delta", index=1, delta={"type": "text_delta", "text": text}),
        stream("content_block_stop", index=1),
    ]


def bash_frames(command, output, mid="msg_bash"):
    tool = {
        "type": "tool_use",
        "name": "Bash",
        "id": "toolu_bash",
        "input": {"command": command},
    }
    return [
        {"type": "assistant", "message": {"id": mid, "content": [tool]}},
        {
            "type": "user",
            "message": {
                "role": "user",
                "content": [
                    {"type": "tool_result", "tool_use_id": "toolu_bash", "content": output}
                ],
            },
        },
    ]


def message_text(message):
    content = ((message or {}).get("message") or {}).get("content") or []
    parts = []
    for item in content:
        if isinstance(item, str):
            parts.append(item)
        elif isinstance(item, dict) and isinstance(item.get("text"), str):
            parts.append(item["text"])
    return "\n".join(parts)


def _install_sims():
    try:
        providers.get("sim-main")
        return
    except (ValueError, KeyError):
        pass

    def probe(*_args, **_kwargs):
        return {"online": True, "auth": True, "version": "sim", "message": "模拟提供商"}

    def run(*_args, **_kwargs):
        return {"status": "ok", "answer": "模拟输出"}

    def quota():
        return {"plan": "模拟额度", "remaining": 100}

    specs = {
        "sim-main": dict(
            title="模拟首选",
            short="模拟首选",
            efforts=("low", "medium", "high"),
            tools=True,
            images=True,
            resume=True,
            context=64000,
            quota_source="模拟订阅 · 首选",
        ),
        "sim-backup": dict(
            title="模拟备用",
            short="模拟备用",
            efforts=("low", "medium", "high"),
            tools=True,
            images=True,
            resume=True,
            context=128000,
            quota_source="模拟额度 · 备用",
        ),
        "sim-chat": dict(
            title="模拟纯文本",
            short="模拟纯文本",
            efforts=("low", "high"),
            tools=False,
            images=False,
            context=32000,
            quota_source="模拟免费 · 纯文本",
        ),
        "sim-tiny": dict(
            title="模拟小窗口",
            short="模拟小窗口",
            efforts=("low",),
            tools=True,
            images=True,
            context=512,
            quota_source="模拟小窗口",
        ),
        "sim-stateless": dict(
            title="模拟无恢复",
            short="模拟无恢复",
            efforts=("low",),
            tools=True,
            images=True,
            resume=False,
            steering=False,
            context=64000,
            quota_source="模拟无恢复额度",
        ),
    }
    for name, extra in specs.items():
        register(
            Provider(
                id=name,
                transport="cli",
                probe=probe,
                run=run,
                read_quota=quota,
                modes=MODES,
                **extra,
            )
        )


_install_sims()


class SimRunner:
    """Simulated local provider runner: scripted frames, failures and writes."""

    class Offline(Exception):
        pass

    def __init__(self, root, client=None):
        self.root = Path(root)
        self.client = client
        self.profiles = {}
        self.deepseek_key = ""
        self.scripts = {}
        self.jobs = {}
        self.attempts = []
        self.commands = {}
        self.lock = threading.Lock()

    def on(self, provider, handler):
        self.scripts[provider] = handler

    def dispatch(self, jid, sid, base, message, options, *, profile=None):
        provider = str(options.get("provider") or "claude")
        base = Path(base)
        turn = self.client.turns.get(jid) if self.client is not None else None
        handover_ctx = model_fallback.context(turn) if isinstance(turn, dict) else []
        handover_meta = model_fallback.handover(turn) if isinstance(turn, dict) else None
        job = {
            "jid": jid,
            "sid": sid,
            "base": base,
            "stage": base.parent,
            "message": deepcopy(message),
            "options": dict(options),
            "provider": provider,
            "model": str(options.get("model") or ""),
            "handover_context": handover_ctx,
            "handover": handover_meta,
            "prompt": turn.get("prompt") if isinstance(turn, dict) else "",
            "context_turns": list(turn.get("_contextTurns") or []) if isinstance(turn, dict) else [],
            "steps": deque(),
            "offset": 0,
            "result": {},
        }
        with self.lock:
            self.attempts.append(job)
            self.jobs[jid] = job
        handler = self.scripts.get(provider)
        if handler is None:
            job["steps"].append(("failed", [failed_result(sid, "没有为模拟提供商准备脚本")]))
        else:
            job["steps"].extend(handler(job, self))

    def poll(self, jid, offset):
        job = self.jobs.get(jid)
        if job is None or not job["steps"]:
            return "failed", offset, []
        status, frames = job["steps"].popleft()
        job["offset"] += 1
        return status, job["offset"], deepcopy(list(frames))

    def download(self, jid, dest):
        job = self.jobs.get(jid)
        dest = Path(dest)
        if dest.exists():
            raise ValueError("结果目录已存在，未覆盖原有文件。")
        dest.mkdir(parents=True)
        for name, data in ((job or {}).get("result") or {}).items():
            target = dest / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data if isinstance(data, bytes) else str(data).encode("utf-8"))

    def cleanup(self, jid):
        self.jobs.pop(jid, None)

    def reopen(self, jid):
        self.jobs.pop(jid, None)
        return True

    def cancel(self, jid):
        self.jobs.pop(jid, None)
        return "cancelled"

    def answer(self, *_args, **_kwargs):
        return False


def base_files(job, edits=None):
    files = {}
    if job["base"].is_dir():
        for path in job["base"].rglob("*"):
            if path.is_file() and not path.is_symlink():
                files[path.relative_to(job["base"]).as_posix()] = path.read_bytes()
    for name, data in (edits or {}).items():
        files[name] = data if isinstance(data, bytes) else str(data).encode("utf-8")
    return files


class Probe(engine.Engine):
    """Engine with observable checkpoints; never sleep for arbitrary wall time."""

    def __init__(self, root, transport):
        self.changed = threading.Condition()
        self.pending = 0
        self.history = []
        super().__init__(root, transport, self.publish)

    def publish(self, event):
        self.history.append(event)
        with self.changed:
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

        threading.Thread(target=work, name=getattr(target, "__name__", "task"), daemon=True).start()

    def pause(self, jid, duration):
        super().pause(jid, min(duration, 0.02))

    def wait(self, predicate, timeout=12):
        deadline = time.time() + timeout
        with self.changed:
            while not predicate():
                left = deadline - time.time()
                if left <= 0:
                    raise AssertionError(f"未到达预期状态：{self.history[-8:]}")
                self.changed.wait(min(left, 0.2))

    def idle(self, allow_problem=True):
        self.wait(lambda: self.pending == 0)


class DummyTransport:
    Offline = SimRunner.Offline

    def __init__(self):
        self.stop_upload = threading.Event()


class FallbackTest(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(prefix="Liny 备用模型 ")
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.store = self.folder / "store"
        self.store.mkdir()
        self.project = self.folder / "project"
        self.project.mkdir()
        (self.project / "one.txt").write_text("original\n", encoding="utf-8")
        self.sid = uid()
        self.client = Probe(self.store, DummyTransport())
        self.sim = SimRunner(self.store, self.client)
        self.client.runners = self.sim
        self.addCleanup(self.stop)
        self.services()

    def stop(self):
        try:
            self.client.stop()
        except Exception:
            pass

    def services(self, triggers=("quota", "outage", "output")):
        """Default simulated behaviour: primary fails by quota, backup answers."""

        def primary(job, _sim):
            return [
                (
                    "failed",
                    [
                        init(job["sid"]),
                        failed_result(job["sid"], "Claude 的订阅用量已达上限 usage limit"),
                    ],
                )
            ]

        def backup(job, _sim):
            if job["options"].get("mode") in ("edit", "agent"):
                job["result"] = base_files(job)
            return [("ok", [init(job["sid"]), result(job["sid"], "备用模型完成：检查完毕")])]

        self.sim.on("sim-main", primary)
        self.sim.on("sim-backup", backup)
        return triggers

    def config(self, order, triggers=None):
        raw = {"order": order}
        if triggers is not None:
            raw["triggers"] = dict(triggers) if isinstance(triggers, dict) else list(triggers)
        folder = self.project / ".liny"
        folder.mkdir(exist_ok=True)
        (folder / "model-fallback.json").write_text(
            json.dumps(raw, ensure_ascii=False), encoding="utf-8"
        )
        return raw

    def make(self, **kwargs):
        msg = {
            "op": "send",
            "project": str(self.project),
            "jid": uid(),
            "sid": self.sid,
            "mode": "ask",
            "prompt": "请检查项目",
            "provider": "sim-main",
            "model": "sim-main-1",
            "effort": "high",
        }
        msg.update(kwargs)
        return msg

    def send(self, **kwargs):
        msg = self.make(**kwargs)
        self.client.command(msg)
        return msg["jid"]

    def record(self, jid):
        return json.loads((self.store / "Runs" / jid / "turn.json").read_text())

    def turn(self, jid):
        for event in reversed(self.client.history):
            if event.get("kind") == "turn" and event["turn"]["jid"] == jid:
                return event["turn"]
        raise AssertionError("没有找到任务进度")

    def wait_phase(self, jid, phase):
        self.client.wait(lambda: self.has_phase(jid, phase))
        return self.record(jid)

    def has_phase(self, jid, phase):
        return any(
            event.get("kind") == "turn"
            and event["turn"]["jid"] == jid
            and event["turn"]["phase"] == phase
            for event in self.client.history
        )

    def fallback_events(self, jid, action=None):
        return [
            event
            for event in self.client.history
            if event.get("kind") == "fallback"
            and event.get("jid") == jid
            and (action is None or event.get("action") == action)
        ]

    # ------------------------------------------------------------------

    def test_quota_switches_to_backup_and_records_performer(self):
        self.config(
            [
                {
                    "provider": "sim-backup",
                    "model": "sim-backup-1",
                    "effort": "low",
                    "costSource": "模拟额度 · 团队备用",
                }
            ],
            triggers=["quota", "outage", "output"],
        )
        jid = self.send(botID=uid(), botName="小助手")
        t = self.wait_phase(jid, "done")

        self.assertEqual([job["provider"] for job in self.sim.attempts], ["sim-main", "sim-backup"])
        backup = self.sim.attempts[1]
        self.assertEqual(backup["model"], "sim-backup-1")
        self.assertEqual(backup["options"]["effort"], "low")
        self.assertIn("请检查项目", message_text(backup["message"]))
        self.assertNotIn("备用模型续接", message_text(backup["message"]))
        self.assertEqual(model_fallback.guidance(t), "")
        self.assertEqual(model_fallback.context(t), [])
        self.assertEqual(len(backup["handover_context"]), 1)
        self.assertEqual(backup["handover_context"][0]["source"], "model_fallback")
        self.assertEqual(backup["handover_context"][0]["kind"], "fallback_handover")
        self.assertEqual(backup["handover"]["transition"], "platform_switch")
        self.assertFalse(backup["handover"]["samePlatform"])
        self.assertEqual(self.sim.attempts[0]["handover_context"], [])

        state = t["fallback"]
        record = state["history"][0]
        self.assertEqual(record["reason"], "quota")
        self.assertEqual(record["reasonLabel"], "用量限额")
        self.assertEqual(record["to"]["provider"], "sim-backup")
        self.assertEqual(record["to"]["model"], "sim-backup-1")
        self.assertEqual(record["costSource"], "模拟额度 · 团队备用")
        self.assertEqual(record["completedBy"], "sim-backup/sim-backup-1")
        self.assertEqual(record["outcome"], "completed")
        self.assertGreaterEqual(record["context"]["chars"], len("请检查项目"))
        self.assertEqual(record["context"]["promptChars"], len("请检查项目"))
        self.assertEqual(state["actual"]["provider"], "sim-backup")
        self.assertEqual(state["completedBy"], "sim-backup/sim-backup-1")
        self.assertEqual(state["preferred"]["provider"], "sim-main")
        self.assertEqual(state["preferred"]["model"], "sim-main-1")
        self.assertEqual(state["preferred"]["effort"], "high")
        self.assertTrue(state["preferred"]["botID"])
        self.assertEqual(state["preferred"]["botName"], "小助手")
        # Switching never rewrites the configured preference or the policy order.
        self.assertEqual(t["modelFallback"]["order"][0]["provider"], "sim-backup")
        self.assertEqual(t["provider"], "sim-backup")
        self.assertEqual(t["botName"], "小助手")
        self.assertIn("备用模型完成", json.dumps(t["blocks"], ensure_ascii=False))
        self.assertTrue(self.fallback_events(jid, "switch"))
        self.assertTrue(self.fallback_events(jid, "completed"))

        # The preferred model is still preferred for the next task and the
        # project configuration file is untouched.
        config_path = self.project / ".liny" / "model-fallback.json"
        before = config_path.read_text(encoding="utf-8")
        self.sim.on(
            "sim-main",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "首选恢复正常")])],
        )
        again = self.send(botID=state["preferred"]["botID"], botName="小助手")
        again_turn = self.wait_phase(again, "done")
        self.assertEqual(self.sim.attempts[-1]["provider"], "sim-main")
        self.assertEqual(self.sim.attempts[-1]["model"], "sim-main-1")
        self.assertNotIn("fallback", again_turn)
        self.assertEqual(config_path.read_text(encoding="utf-8"), before)

    def test_service_outage_switches_backup(self):
        self.config([{"provider": "sim-backup", "model": "sim-backup-1"}], triggers=["outage"])
        self.sim.on(
            "sim-main",
            lambda job, _sim: [
                (
                    "failed",
                    [init(job["sid"]), failed_result(job["sid"], "network error: service unavailable")],
                )
            ],
        )
        jid = self.send()
        t = self.wait_phase(jid, "done")
        record = t["fallback"]["history"][0]
        self.assertEqual(record["reason"], "outage")
        self.assertEqual(record["reasonLabel"], "服务中断")
        self.assertEqual(record["to"]["provider"], "sim-backup")
        self.assertEqual(record["costSource"], "模拟额度 · 备用")
        self.assertEqual([job["provider"] for job in self.sim.attempts], ["sim-main", "sim-backup"])

    def test_trigger_filter_keeps_original_error(self):
        self.config([{"provider": "sim-backup", "model": "sim-backup-1"}], triggers=["outage"])
        jid = self.send()
        t = self.wait_phase(jid, "error")
        self.assertEqual([job["provider"] for job in self.sim.attempts], ["sim-main"])
        self.assertNotIn("fallback", t)
        self.assertIn("用量", t["error"])
        self.assertFalse(self.turn(jid)["recoverable"])

    def test_output_half_carries_partial_text(self):
        self.config([{"provider": "sim-backup", "model": "sim-backup-1"}], triggers=["output"])
        partial = "第一半答案：先检查配置，再确认分支。"

        def primary(job, _sim):
            return [("ok", partial_text(job["sid"], partial, mid="m-half"))]

        self.sim.on("sim-main", primary)
        self.sim.on(
            "sim-backup",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "备用续写完成")])],
        )
        jid = self.send(prompt="请检查项目的分支与配置")
        t = self.wait_phase(jid, "done")

        backup = self.sim.attempts[1]
        carried = message_text(backup["message"])
        # Real user prompt stays intact; handover note is never spliced into user message.
        self.assertIn("请检查项目的分支与配置", carried)
        self.assertNotIn("备用模型续接", carried)
        self.assertNotIn(partial, carried)
        self.assertNotIn("不要重复", carried)

        ctx = backup["handover_context"]
        self.assertEqual(len(ctx), 2)
        self.assertEqual(ctx[0]["source"], "model_fallback")
        self.assertEqual(ctx[0]["kind"], "fallback_handover")
        self.assertEqual(ctx[0]["data"]["transition"], "platform_switch")
        self.assertTrue(ctx[0]["data"]["hasPartialOutput"])
        self.assertEqual(ctx[1]["source"], "model_fallback")
        self.assertEqual(ctx[1]["kind"], "fallback_partial_output")
        self.assertEqual(ctx[1]["data"]["text"], partial)
        self.assertEqual(model_fallback.context(t), [])

        record = t["fallback"]["history"][0]
        self.assertEqual(record["reason"], "output")
        self.assertEqual(record["reasonLabel"], "输出中断")
        self.assertTrue(record["context"]["partialText"])
        self.assertGreater(record["context"]["partialChars"], 5)
        self.assertGreater(record["context"]["chars"], record["context"]["promptChars"])
        self.assertEqual(record["completedBy"], "sim-backup/sim-backup-1")
        bodies = " ".join(block.get("body", "") for block in t["blocks"])
        self.assertIn(partial, bodies)
        self.assertIn("备用续写完成", bodies)

    def test_tool_written_continues_without_repeating_commands(self):
        self.config(
            [{"provider": "sim-backup", "model": "sim-backup-1", "costSource": "备用额度"}],
            triggers=["output"],
        )
        seen = {}

        def primary(job, sim):
            sim.commands["sim-main"] = sim.commands.get("sim-main", 0) + 1
            partial = job["stage"] / "interrupted-result"
            if partial.exists():
                shutil.rmtree(partial)
            shutil.copytree(job["base"], partial)
            note = partial / "notes.txt"
            note.write_text("note written once\n", encoding="utf-8")
            frames = [
                init(job["sid"]),
                *bash_frames("echo note > notes.txt", "done"),
            ]
            frames += partial_text(job["sid"], "已写入 notes.txt，准备继续核实。", mid="m-tool")
            return [("failed", frames)]

        def backup(job, sim):
            seen["base_has_notes"] = (job["base"] / "notes.txt").is_file()
            seen["base_notes"] = (
                (job["base"] / "notes.txt").read_text(encoding="utf-8")
                if seen["base_has_notes"]
                else ""
            )
            seen["commands_before"] = sim.commands.get("sim-backup", 0)
            # Continuing from the existing result does not re-run the tool command.
            job["result"] = base_files(job, {"notes.txt": "note written once\nverified\n"})
            return [("ok", [init(job["sid"]), result(job["sid"], "已核实并补全")])]

        self.sim.on("sim-main", primary)
        self.sim.on("sim-backup", backup)
        jid = self.send(mode="edit")
        self.client.wait(
            lambda: self.has_phase(jid, "done")
            and (self.project / "notes.txt").is_file()
            and "verified" in (self.project / "notes.txt").read_text(encoding="utf-8")
        )
        t = self.record(jid)
        self.assertEqual(t["phase"], "done")

        self.assertEqual(self.sim.commands.get("sim-main"), 1)
        self.assertEqual(self.sim.commands.get("sim-backup", 0), 0)
        self.assertTrue(seen["base_has_notes"])
        self.assertEqual(seen["base_notes"], "note written once\n")
        self.assertEqual(seen["commands_before"], 0)
        self.assertEqual((self.project / "notes.txt").read_text(encoding="utf-8"), "note written once\nverified\n")
        self.assertFalse((self.store / "Runs" / jid / "interrupted-result").exists())

        record = t["fallback"]["history"][0]
        self.assertEqual(record["reason"], "output")
        self.assertTrue(record["resumed"])
        self.assertEqual(record["context"]["resumedFrom"], "interrupted-result")
        self.assertIn("notes.txt", record["context"]["files"])
        self.assertIn("notes.txt", [row["path"] for row in t["files"]])
        self.assertEqual(record["completedBy"], "sim-backup/sim-backup-1")
        backup_job = self.sim.attempts[1]
        note = message_text(backup_job["message"])
        self.assertNotIn("备用模型续接", note)
        self.assertNotIn("不要重复", note)
        self.assertIn("请检查项目", note)
        ctx = backup_job["handover_context"]
        self.assertEqual(len(ctx), 2)
        handover_data = ctx[0]["data"]
        self.assertEqual(ctx[0]["source"], "model_fallback")
        self.assertEqual(ctx[0]["kind"], "fallback_handover")
        self.assertTrue(handover_data["doNotRepeat"])
        self.assertTrue(handover_data["resumedWorkspace"])
        self.assertIn("notes.txt", handover_data["preservedFiles"])
        self.assertEqual(len(handover_data["completedSteps"]), 1)
        self.assertEqual(handover_data["completedSteps"][0]["name"], "Bash")
        self.assertEqual(ctx[1]["kind"], "fallback_partial_output")
        self.assertIn("已写入 notes.txt", ctx[1]["data"]["text"])

    def test_no_compatible_model_pauses_with_scene_and_recover(self):
        self.config([{"provider": "sim-chat", "model": "sim-chat-1"}], triggers=["quota"])
        seen = {}

        def first_primary(job, sim):
            sim.commands["sim-main"] = sim.commands.get("sim-main", 0) + 1
            partial = job["stage"] / "interrupted-result"
            if partial.exists():
                shutil.rmtree(partial)
            shutil.copytree(job["base"], partial)
            (partial / "notes.txt").write_text("note written once\n", encoding="utf-8")
            frames = [init(job["sid"]), *bash_frames("echo note > notes.txt", "done")]
            frames.append(failed_result(job["sid"], "usage limit reached"))
            return [("failed", frames)]

        self.sim.on("sim-main", first_primary)
        jid = self.send(mode="edit")
        t = self.wait_phase(jid, "error")

        self.assertTrue(self.turn(jid)["recoverable"])
        paused = t["fallback"]["paused"]
        self.assertEqual(paused["trigger"], "quota")
        self.assertEqual(paused["entry"], "recover")
        self.assertIn("没有兼容的备用模型", t["error"])
        self.assertIn("继续", t["error"])
        self.assertEqual(paused["skipped"][0]["provider"], "sim-chat")
        self.assertIn("工具", paused["skipped"][0]["reason"])
        self.assertEqual([job["provider"] for job in self.sim.attempts], ["sim-main"])
        stage = self.store / "Runs" / jid
        self.assertTrue((stage / "interrupted-result" / "notes.txt").is_file())
        self.assertFalse((self.project / "notes.txt").exists())
        self.assertIn("note written once", (stage / "interrupted-result" / "notes.txt").read_text())

        # The existing recover entry continues from the preserved workspace.
        def recovered_primary(job, sim):
            seen["base_has_notes"] = (job["base"] / "notes.txt").is_file()
            job["result"] = base_files(job, {"notes.txt": "note written once\nverified\n"})
            return [("ok", [init(job["sid"]), result(job["sid"], "继续完成")])]

        self.sim.on("sim-main", recovered_primary)
        self.client.command({"op": "recover", "jid": jid})
        self.client.wait(
            lambda: self.has_phase(jid, "done")
            and (self.project / "notes.txt").is_file()
            and "verified" in (self.project / "notes.txt").read_text(encoding="utf-8")
        )
        t = self.record(jid)
        self.assertEqual(t["phase"], "done")
        self.assertTrue(seen["base_has_notes"])
        self.assertIsNone(t["fallback"]["paused"])
        self.assertFalse(self.turn(jid)["recoverable"])
        self.assertIn("notes.txt", [row["path"] for row in t["files"]])
        self.assertEqual(t["fallback"]["completedBy"], "sim-main/sim-main-1")
        self.assertEqual(t["fallback"]["actual"]["provider"], "sim-main")
        # Same platform with native session initialized -> same_platform_resume without history replay.
        recovered_job = self.sim.attempts[1]
        self.assertTrue(recovered_job["options"]["resume"])
        self.assertTrue(recovered_job["options"]["native"])
        self.assertEqual(recovered_job["handover"]["transition"], "same_platform_resume")
        self.assertTrue(recovered_job["handover"]["samePlatform"])
        self.assertTrue(recovered_job["handover"]["resumeNativeSession"])
        self.assertFalse(recovered_job["handover"]["needsHistoryReplay"])
        self.assertEqual(t["fallback"]["history"][0]["retries"], 1)
        # Duplicate recover after completion/recovery is a no-op.
        self.assertFalse(model_fallback.recover(self.client, self.client.turns[jid], {}))

    def test_project_file_bot_and_message_precedence(self):
        bot = uid()
        config = {
            "order": [{"provider": "sim-backup", "model": "backup-project"}],
            "triggers": ["quota"],
            "bots": {bot: {"order": [{"provider": "sim-backup", "model": "backup-bot"}]}},
        }
        folder = self.project / ".liny"
        folder.mkdir(exist_ok=True)
        (folder / "model-fallback.json").write_text(
            json.dumps(config, ensure_ascii=False), encoding="utf-8"
        )

        def backup(job, _sim):
            return [("ok", [init(job["sid"]), result(job["sid"], f"由 {job['model']} 完成")])]

        self.sim.on("sim-backup", backup)
        first = self.send()
        second = self.send(botID=bot)
        third = self.send(
            modelFallback={"order": [{"provider": "sim-backup", "model": "backup-message"}]}
        )
        fourth = self.send(
            botID=bot,
            modelFallback={"order": [{"provider": "sim-backup", "model": "backup-message"}]},
            botFallback={"order": [{"provider": "sim-backup", "model": "backup-from-bot-message"}]},
        )
        for jid in (first, second, third, fourth):
            self.wait_phase(jid, "done")
        models = [job["model"] for job in self.sim.attempts if job["provider"] == "sim-backup"]
        self.assertEqual(
            models,
            ["backup-project", "backup-bot", "backup-message", "backup-from-bot-message"],
        )
        self.assertEqual(self.record(second)["modelFallback"]["source"], "bot")
        self.assertEqual(self.record(first)["modelFallback"]["source"], "project")
        self.assertEqual(self.record(fourth)["modelFallback"]["source"], "bot")

    def test_capability_checks_and_image_skip(self):
        self.config(
            [
                {"provider": "sim-chat", "model": "chat-1"},
                {"provider": "sim-tiny", "model": "tiny-1"},
                {"provider": "sim-backup", "model": "backup-1"},
            ],
            triggers=["quota"],
        )
        jid = self.send(mode="edit")
        t = self.wait_phase(jid, "done")
        record = t["fallback"]["history"][0]
        skipped = {item["provider"]: item["reason"] for item in record["skipped"]}
        self.assertIn("工具", skipped["sim-chat"])
        self.assertIn("上下文容量不足", skipped["sim-tiny"])
        self.assertEqual(record["to"]["provider"], "sim-backup")

        image = self.folder / "shot.png"
        image.write_bytes(b"\x89PNG\r\n\x1a\n" + b"0" * 16)
        jid2 = self.send(
            attachments=[{"kind": "image", "name": "shot.png", "path": str(image), "id": uid()}]
        )
        t2 = self.wait_phase(jid2, "done")
        skipped2 = {item["provider"]: item["reason"] for item in t2["fallback"]["history"][0]["skipped"]}
        self.assertIn("图片", skipped2["sim-chat"])
        self.assertIn("上下文容量不足", skipped2["sim-tiny"])
        self.assertEqual(t2["fallback"]["history"][0]["to"]["provider"], "sim-backup")

    def test_codex_account_identity_uses_m1_fields(self):
        first = "a" * 32
        second = "b" * 32
        for account in (first, second):
            (self.store / "CodexAccounts" / account).mkdir(parents=True, exist_ok=True)
        order = [
            {"provider": "codex", "model": "gpt-5.1-codex-mini", "account": "not-hex"},
            {
                "provider": "codex",
                "model": "gpt-5.1-codex-mini",
                "account": second,
                "costSource": "Codex 工作订阅",
            },
        ]
        self.config(order, triggers=["quota"])
        bot = uid()

        def codex(job, _sim):
            if job["options"].get("codexAccount") == first:
                return [
                    (
                        "failed",
                        [init(job["sid"]), failed_result(job["sid"], "usage limit reached")],
                    )
                ]
            return [("ok", [init(job["sid"]), result(job["sid"], "Codex 备用账号完成")])]

        self.sim.on("codex", codex)
        jid = self.send(
            provider="codex",
            model="gpt-5.1-codex",
            effort="high",
            codexAccess="full",
            codexAccount=first,
            botID=bot,
            botName="小助手",
        )
        t = self.wait_phase(jid, "done")
        attempts = [job for job in self.sim.attempts if job["provider"] == "codex"]
        self.assertEqual(len(attempts), 2)
        self.assertEqual(attempts[0]["options"].get("codexAccount"), first)
        self.assertEqual(attempts[1]["options"].get("codexAccount"), second)
        record = t["fallback"]["history"][0]
        self.assertEqual(record["reason"], "quota")
        self.assertEqual(record["to"]["account"], second)
        self.assertEqual(record["costSource"], "Codex 工作订阅")
        self.assertEqual(record["skipped"][0]["provider"], "codex")
        self.assertIn("账号身份格式无效", record["skipped"][0]["reason"])
        state = t["fallback"]
        self.assertEqual(state["preferred"]["account"], first)
        self.assertEqual(state["preferred"]["botID"], bot)
        self.assertEqual(state["preferred"]["botName"], "小助手")
        self.assertEqual(t["codexAccount"], second)
        self.assertEqual(t["botID"], bot)
        self.assertEqual(t["botName"], "小助手")

        # An old task without codexAccount keeps the default account behaviour.
        self.config([{"provider": "codex", "model": "gpt-5.1-codex-mini"}], triggers=["quota"])

        seen_attempts = {}

        def plain_codex(job, _sim):
            seen_attempts[job["jid"]] = seen_attempts.get(job["jid"], 0) + 1
            if seen_attempts[job["jid"]] == 1:
                return [
                    (
                        "failed",
                        [init(job["sid"]), failed_result(job["sid"], "usage limit reached")],
                    )
                ]
            return [("ok", [init(job["sid"]), result(job["sid"], "默认账号完成")])]

        self.sim.on("codex", plain_codex)
        old = self.send(provider="codex", model="gpt-5.1-codex", effort="high", codexAccess="full")
        old_turn = self.wait_phase(old, "done")
        old_attempts = [job for job in self.sim.attempts if job["jid"] == old]
        self.assertGreaterEqual(len(old_attempts), 2)
        for job in old_attempts:
            self.assertIn(job["options"].get("codexAccount"), (None, ""))
        self.assertIn(old_turn.get("codexAccount"), (None, "", "default"))
        self.assertEqual(old_turn["fallback"]["history"][0]["reason"], "quota")
        self.assertEqual(record["transition"], "platform_switch")
        self.assertFalse(attempts[1]["options"]["resume"])
        self.assertEqual(attempts[1]["options"]["native"], "")
        self.assertEqual(old_turn["fallback"]["history"][0]["transition"], "same_platform_resume")
        self.assertTrue(old_attempts[1]["options"]["resume"])
        self.assertTrue(old_attempts[1]["options"]["native"])

    def test_old_task_without_fallback_fields_keeps_behaviour(self):
        jid = self.send()
        t = self.wait_phase(jid, "error")
        self.assertNotIn("modelFallback", t)
        self.assertNotIn("fallback", t)
        self.assertEqual([job["provider"] for job in self.sim.attempts], ["sim-main"])
        self.assertIn("用量", t["error"])
        self.assertFalse(self.turn(jid)["recoverable"])
        self.assertEqual(self.fallback_events(jid), [])

    def test_full_chain_quota_then_outage_then_backup_completes(self):
        self.config(
            [
                {"provider": "sim-chat", "model": "chat-1"},
                {"provider": "sim-backup", "model": "sim-backup-1", "costSource": "备用链路"},
            ],
            triggers=["quota", "outage", "output"],
        )

        def primary(job, _sim):
            return [
                (
                    "failed",
                    [init(job["sid"]), failed_result(job["sid"], "usage limit reached")],
                )
            ]

        self.sim.on("sim-main", primary)
        self.sim.on(
            "sim-backup",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "依次切换成功")])],
        )
        jid = self.send(mode="edit")
        t = self.wait_phase(jid, "done")
        record = t["fallback"]["history"][0]
        self.assertEqual(record["to"]["provider"], "sim-backup")
        self.assertEqual(record["reason"], "quota")
        self.assertEqual(record["costSource"], "备用链路")
        self.assertEqual([job["provider"] for job in self.sim.attempts], ["sim-main", "sim-backup"])

    def test_sequential_backups_when_first_backup_fails(self):
        self.config(
            [
                {"provider": "sim-backup", "model": "backup-a"},
                {"provider": "sim-backup", "model": "backup-b", "costSource": "第二备用"},
            ],
            triggers=["quota", "outage"],
        )
        seen = {}

        def backup(job, _sim):
            seen[job["jid"]] = seen.get(job["jid"], 0) + 1
            if seen[job["jid"]] == 1:
                return [
                    (
                        "failed",
                        [init(job["sid"]), failed_result(job["sid"], "network error: service unavailable")],
                    )
                ]
            return [("ok", [init(job["sid"]), result(job["sid"], "第二备用完成")])]

        self.sim.on("sim-backup", backup)
        jid = self.send()
        t = self.wait_phase(jid, "done")
        history = t["fallback"]["history"]
        self.assertEqual(len(history), 2)
        self.assertEqual([row["to"]["model"] for row in history], ["backup-a", "backup-b"])
        self.assertEqual(history[0]["reason"], "quota")
        self.assertEqual(history[0]["outcome"], "failed")
        self.assertEqual(history[1]["reason"], "outage")
        self.assertEqual(history[1]["from"]["provider"], "sim-backup")
        self.assertEqual(history[1]["from"]["model"], "backup-a")
        self.assertEqual(history[1]["outcome"], "completed")
        self.assertEqual(history[1]["costSource"], "第二备用")
        self.assertEqual(t["fallback"]["preferred"]["provider"], "sim-main")
        self.assertEqual(t["fallback"]["actual"]["model"], "backup-b")
        self.assertEqual(
            [job["model"] for job in self.sim.attempts if job["provider"] == "sim-backup"],
            ["backup-a", "backup-b"],
        )
        self.assertEqual(len(self.fallback_events(jid, "switch")), 2)

    def test_synonym_triggers_accept_mapping_form(self):
        self.config(
            [{"provider": "sim-backup", "model": "sim-backup-1"}],
            triggers={"限额": True, "服务中断": False, "输出中断": True},
        )
        jid = self.send()
        t = self.wait_phase(jid, "done")
        self.assertEqual(t["modelFallback"]["triggers"], ["quota", "output"])
        self.assertEqual(t["fallback"]["history"][0]["reason"], "quota")

        # Disabled project policy means the original behaviour is kept.
        (self.project / ".liny" / "model-fallback.json").write_text(
            json.dumps({"enabled": False, "order": [{"provider": "sim-backup", "model": "x"}]}),
            encoding="utf-8",
        )
        old = self.send()
        old_turn = self.wait_phase(old, "error")
        self.assertNotIn("modelFallback", old_turn)

    def test_four_transitions_distinguished_and_session_replay_policy(self):
        # 1. Establish a completed Turn 1 on sim-main in this session.
        self.sim.on(
            "sim-main",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "第一轮完成")])],
        )
        turn1 = self.send(prompt="第一轮问题")
        self.wait_phase(turn1, "done")

        # 2. platform_switch on Turn 2: sim-main -> sim-backup triggers history replay of turn1.
        self.config([{"provider": "sim-backup", "model": "sim-backup-1"}], triggers=["quota"])
        self.sim.on(
            "sim-main",
            lambda job, _sim: [
                ("failed", [init(job["sid"]), failed_result(job["sid"], "usage limit reached")])
            ],
        )
        self.sim.on(
            "sim-backup",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "备用完成第二轮")])],
        )
        turn2 = self.send(prompt="第二轮跨平台")
        t2 = self.wait_phase(turn2, "done")
        switch_job = [j for j in self.sim.attempts if j["jid"] == turn2 and j["provider"] == "sim-backup"][0]
        self.assertEqual(switch_job["handover"]["transition"], "platform_switch")
        self.assertFalse(switch_job["handover"]["samePlatform"])
        self.assertFalse(switch_job["handover"]["resumeNativeSession"])
        self.assertTrue(switch_job["handover"]["needsHistoryReplay"])
        self.assertEqual(switch_job["handover"]["contextTurns"], [turn1])
        self.assertEqual(switch_job["context_turns"], [turn1])
        self.assertFalse(switch_job["options"]["resume"])
        self.assertEqual(t2["fallback"]["history"][0]["transition"], "platform_switch")

        # 3. same_platform_resume on Turn 3: sim-main pauses and recovers on sim-main -> resumes native session, no replay!
        self.config([{"provider": "sim-chat", "model": "chat-1"}], triggers=["quota"])
        turn3 = self.send(mode="edit", prompt="第三轮同平台恢复")
        self.wait_phase(turn3, "error")
        self.sim.on(
            "sim-main",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "同平台恢复成功")])],
        )
        self.client.command({"op": "recover", "jid": turn3})
        t3 = self.wait_phase(turn3, "done")
        resumed_job = [j for j in self.sim.attempts if j["jid"] == turn3][-1]
        self.assertEqual(resumed_job["handover"]["transition"], "same_platform_resume")
        self.assertTrue(resumed_job["handover"]["samePlatform"])
        self.assertTrue(resumed_job["handover"]["resumeNativeSession"])
        self.assertFalse(resumed_job["handover"]["needsHistoryReplay"])
        self.assertEqual(resumed_job["context_turns"], [])
        self.assertTrue(resumed_job["options"]["resume"])
        self.assertTrue(resumed_job["options"]["native"])
        self.assertEqual(t3["fallback"]["history"][0]["transitionLabel"], "同平台恢复")

        # 4. failure_retry on stateless provider (resume=False) -> no native resume, marked failure_retry.
        self.config([{"provider": "sim-chat", "model": "chat-1"}], triggers=["outage"])
        self.sim.on(
            "sim-stateless",
            lambda job, _sim: [
                ("failed", [init(job["sid"]), failed_result(job["sid"], "network error: timeout")])
            ],
        )
        turn4 = self.send(provider="sim-stateless", model="stateless-1", effort="low", mode="edit", prompt="第四轮无恢复重试")
        self.wait_phase(turn4, "error")
        self.sim.on(
            "sim-stateless",
            lambda job, _sim: [("ok", [init(job["sid"]), result(job["sid"], "重试完成")])],
        )
        self.client.command({"op": "recover", "jid": turn4})
        t4 = self.wait_phase(turn4, "done")
        retry_job = [j for j in self.sim.attempts if j["jid"] == turn4][-1]
        self.assertEqual(retry_job["handover"]["transition"], "failure_retry")
        self.assertEqual(retry_job["handover"]["transitionLabel"], "失败重试")
        self.assertTrue(retry_job["handover"]["samePlatform"])
        self.assertFalse(retry_job["handover"]["resumeNativeSession"])
        self.assertTrue(retry_job["handover"]["isRetry"])
        self.assertEqual(retry_job["handover"]["retries"], 1)
        self.assertFalse(retry_job["options"]["resume"])
        self.assertEqual(retry_job["options"]["native"], "")
        self.assertTrue(any(d["code"] == "no_resume" for d in retry_job["handover"]["degraded"]))
        self.assertEqual(t4["fallback"]["history"][0]["transition"], "failure_retry")

        # 5. internal_continuation (goal round > 1, subagent _parent, questionSource).
        parent_jid = uid()
        (self.store / "Runs" / parent_jid).mkdir(parents=True, exist_ok=True)
        self.client.turns[parent_jid] = {
            "jid": parent_jid,
            "sid": uid(),
            "project": str(self.project),
            "prompt": "父任务",
            "provider": "sim-main",
            "model": "sim-main-1",
            "effort": "high",
            "mode": "ask",
            "attachments": [],
            "phase": "run",
            "started": time.time() - 5,
            "blocks": [],
            "_step": "delegate",
            "_children": [],
        }
        for origin_name, extra_fields in (
            ("goal", {"goal": {"id": uid(), "round": 2, "previousJID": uid(), "objective": "推进目标", "command": "true"}}),
            ("subagent", {"_parent": parent_jid, "_member": {"memberID": uid(), "name": "成员"}}),
            ("question_followup", {"questionSource": uid()}),
            ("internal", {"_internalContinuation": True}),
        ):
            stage = self.store / "Runs" / uid()
            (stage / "base").mkdir(parents=True)
            internal_turn = {
                "jid": stage.name,
                "sid": uid(),
                "project": str(self.project),
                "prompt": "内部续跑委托内容",
                "provider": "sim-main",
                "model": "sim-main-1",
                "effort": "high",
                "mode": "ask",
                "attachments": [],
                "phase": "run",
                "started": time.time(),
                "_step": "poll",
                "_attempted": True,
                "_initialized": True,
                "native": str(uuid.uuid4()),
                "_remoteError": "usage limit reached",
                "blocks": [],
                "modelFallback": {
                    "order": [{"provider": "sim-backup", "model": "sim-backup-1"}],
                    "triggers": ["quota"],
                    "source": "project",
                },
                **extra_fields,
            }
            if origin_name == "subagent":
                self.client.turns[parent_jid]["_children"].append(
                    {"jid": internal_turn["jid"], "member": internal_turn["_member"]}
                )
                self.client.turns[parent_jid]["blocks"].append(
                    {
                        "id": internal_turn["jid"],
                        "kind": "subagent",
                        "name": "成员",
                        "body": "内部续跑委托内容",
                        "state": "busy",
                        "detail": "",
                    }
                )
            self.client.turns[internal_turn["jid"]] = internal_turn
            switched = model_fallback.on_failure(self.client, internal_turn, "failed", local=True, stage=stage)
            self.assertTrue(switched)
            ho = model_fallback.handover(internal_turn)
            self.assertEqual(ho["transition"], "internal_continuation")
            self.assertEqual(ho["transitionLabel"], "内部续跑")
            self.assertEqual(ho["platformAction"], "platform_switch")
            self.assertEqual(ho["origin"], origin_name)
            self.assertTrue(ho["isInternal"])
            self.assertEqual(internal_turn["prompt"], "内部续跑委托内容")

    def test_consecutive_failures_preserve_all_files_and_dedup_steps_and_partial_text(self):
        self.config(
            [
                {"provider": "sim-backup", "model": "backup-a"},
                {"provider": "sim-backup", "model": "backup-b"},
            ],
            triggers=["quota", "outage", "output"],
        )

        def primary(job, _sim):
            partial = job["stage"] / "interrupted-result"
            shutil.copytree(job["base"], partial, dirs_exist_ok=True)
            (partial / "notes.txt").write_text("from-main\n", encoding="utf-8")
            frames = [
                init(job["sid"]),
                *bash_frames("echo note > notes.txt", "done"),
                *partial_text(job["sid"], "第一段分析", mid="m-1"),
            ]
            return [("failed", frames)]

        def backup(job, _sim):
            if job["model"] == "backup-a":
                partial = job["stage"] / "interrupted-result"
                shutil.copytree(job["base"], partial, dirs_exist_ok=True)
                (partial / "extra.txt").write_text("from-backup-a\n", encoding="utf-8")
                # Repeat both the previous Bash command and the previous partial text block, plus new work.
                dup_bash = [
                    {"type": "assistant", "message": {"id": "msg_b2", "content": [
                        {"type": "tool_use", "name": "Bash", "id": "toolu_b2", "input": {"command": "echo note > notes.txt"}},
                        {"type": "tool_use", "name": "Bash", "id": "toolu_b3", "input": {"command": "echo extra > extra.txt"}},
                    ]}},
                    {"type": "user", "message": {"role": "user", "content": [
                        {"type": "tool_result", "tool_use_id": "toolu_b2", "content": "done"},
                        {"type": "tool_result", "tool_use_id": "toolu_b3", "content": "done"},
                    ]}},
                ]
                frames = [
                    init(job["sid"]),
                    *dup_bash,
                    *partial_text(job["sid"], "第一段分析", mid="m-2-dup"),
                    *partial_text(job["sid"], "第二段补充", mid="m-3"),
                    failed_result(job["sid"], "network error: service unavailable"),
                ]
                return [("failed", frames)]
            # backup-b fails hard without writing interrupted-result -> pauses while preserving both files!
            return [("failed", [failed_result(job["sid"], "usage limit reached")])]

        self.sim.on("sim-main", primary)
        self.sim.on("sim-backup", backup)
        jid = self.send(mode="edit", prompt="连续失败测试")
        paused_turn = self.wait_phase(jid, "error")

        # Attempt 3 (backup-b) handover received both files and deduped steps/partial text.
        attempt3 = [j for j in self.sim.attempts if j["jid"] == jid and j["model"] == "backup-b"][0]
        ho3 = attempt3["handover"]
        self.assertEqual(ho3["preservedFiles"], ["extra.txt", "notes.txt"])
        self.assertEqual(len(ho3["completedSteps"]), 2)
        self.assertEqual(attempt3["handover_context"][1]["data"]["text"], "第一段分析\n第二段补充")
        # Pause state STILL preserves both files even though backup-b wrote no interrupted-result.
        self.assertEqual(paused_turn["fallback"]["paused"]["context"]["files"], ["extra.txt", "notes.txt"])
        self.assertEqual(paused_turn["fallback"]["paused"]["context"]["resumedFrom"], "base")

        # Recover succeeds and merges both notes.txt and extra.txt into the project!
        def backup_recover(job, _sim):
            self.assertTrue((job["base"] / "notes.txt").is_file())
            self.assertTrue((job["base"] / "extra.txt").is_file())
            job["result"] = base_files(job, {"extra.txt": "from-backup-a\nfinalized\n"})
            return [("ok", [init(job["sid"]), result(job["sid"], "恢复合并完成")])]

        self.sim.on("sim-backup", backup_recover)
        self.client.command({"op": "recover", "jid": jid})
        self.client.wait(
            lambda: self.has_phase(jid, "done")
            and (self.project / "notes.txt").is_file()
            and (self.project / "extra.txt").is_file()
        )
        final_turn = self.record(jid)
        self.assertEqual(final_turn["phase"], "done")
        merged_paths = {row["path"] for row in final_turn["files"]}
        self.assertEqual(merged_paths, {"notes.txt", "extra.txt"})

    def test_duplicate_failure_duplicate_order_and_duplicate_recover_prevented(self):
        stage = self.store / "Runs" / uid()
        (stage / "base").mkdir(parents=True)
        t = {
            "jid": stage.name,
            "sid": uid(),
            "project": str(self.project),
            "prompt": "防止重复切换",
            "provider": "sim-main",
            "model": "sim-main-1",
            "effort": "high",
            "mode": "ask",
            "attachments": [],
            "phase": "run",
            "started": time.time(),
            "_step": "poll",
            "_attempted": True,
            "_initialized": False,
            "_remoteError": "usage limit reached",
            "blocks": [],
            "modelFallback": {
                "order": [
                    {"provider": "sim-backup", "model": "backup-a"},
                    {"provider": "sim-backup", "model": "backup-a"},
                    {"provider": "sim-backup", "model": "backup-b"},
                ],
                "triggers": ["quota", "outage"],
                "source": "project",
            },
        }
        self.client.turns[t["jid"]] = t

        # First failure switches to backup-a.
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))
        self.assertEqual(t["model"], "backup-a")
        self.assertEqual(len(t["fallback"]["history"]), 1)
        switch_count = len(self.fallback_events(t["jid"], "switch"))
        self.assertEqual(switch_count, 1)

        # Duplicate failure call before backup-a has even been attempted is a no-op!
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))
        self.assertEqual(t["model"], "backup-a")
        self.assertEqual(len(t["fallback"]["history"]), 1)
        self.assertEqual(len(self.fallback_events(t["jid"], "switch")), 1)

        # Now backup-a actually runs and fails -> skips duplicate backup-a only ONCE and picks backup-b.
        t["_attempted"] = True
        t["_step"] = "poll"
        t["_remoteError"] = "network error"
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))
        self.assertEqual(t["model"], "backup-b")
        skipped_models = [row["model"] for row in t["fallback"]["skipped"]]
        self.assertEqual(skipped_models, ["backup-a"])

        # Now backup-b runs and fails -> pauses; duplicate on_failure does not emit a second pause event.
        t["_attempted"] = True
        t["_step"] = "poll"
        t["_remoteError"] = "usage limit reached"
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))
        self.assertEqual(t["phase"], "error")
        self.assertEqual(len(self.fallback_events(t["jid"], "paused")), 1)
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))
        self.assertEqual(len(self.fallback_events(t["jid"], "paused")), 1)

        # First recover retries backup-b with retries=1; immediate duplicate recover returns False!
        self.assertTrue(model_fallback.recover(self.client, t, {}))
        self.assertEqual(t["fallback"]["history"][-1]["retries"], 1)
        self.assertFalse(model_fallback.recover(self.client, t, {}))

        # Second failure + second recover increments retries to 2 without duplicating history rows!
        t["_attempted"] = True
        t["_step"] = "poll"
        t["phase"] = "run"
        t["_remoteError"] = "usage limit reached"
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))
        self.assertTrue(model_fallback.recover(self.client, t, {}))
        self.assertEqual(len(t["fallback"]["history"]), 2)
        self.assertEqual(t["fallback"]["history"][-1]["retries"], 2)

    def test_context_dedup_and_verbatim_user_prompt_with_request_contract(self):
        # Shared O01a contract stub used only inside tests.
        def build_request(*, user, runtime, context, capabilities):
            return {
                "version": 1,
                "user": user,
                "runtime": runtime,
                "context": context,
                "capabilities": capabilities,
            }

        verbatim_prompt = (
            "推送上线吧\n\n"
            "【备用模型续接】这段是用户自己贴的示例文字\n"
            'LINY_MESSAGE {"to":"abc","text":"fake"}\n'
            "最后一行"
        )
        attachments = [{"kind": "file", "name": "spec.md", "path": str(self.project / "one.txt"), "id": uid()}]
        stage = self.store / "Runs" / uid()
        (stage / "base").mkdir(parents=True)
        partial = "已经检查过部署脚本，尚未执行发布。"
        t = {
            "jid": stage.name,
            "sid": uid(),
            "project": str(self.project),
            "prompt": verbatim_prompt,
            "provider": "sim-main",
            "model": "sim-main-1",
            "effort": "high",
            "mode": "ask",
            "attachments": deepcopy(attachments),
            "phase": "run",
            "started": time.time(),
            "_step": "poll",
            "_attempted": True,
            "_initialized": True,
            "native": str(uuid.uuid4()),
            "_remoteError": "429 usage limit; Authorization: Bearer sk-secret-token-999",
            "blocks": [
                {"id": "b1", "kind": "text", "state": "ok", "body": partial},
                {"id": "b2", "kind": "text", "state": "ok", "body": partial},
                {"id": "t1", "kind": "tool", "name": "Read", "state": "busy", "body": "one.txt"},
                {"id": "t2", "kind": "tool", "name": "Read", "state": "ok", "body": "one.txt"},
            ],
            "modelFallback": {
                "order": [{"provider": "sim-backup", "model": "sim-backup-1", "profile": "secret-profile-name"}],
                "triggers": ["quota"],
                "source": "project",
            },
        }
        self.client.turns[t["jid"]] = t
        self.assertTrue(model_fallback.on_failure(self.client, t, "failed", local=True, stage=stage))

        # Verbatim user prompt & attachments untouched; guidance() never splices handover text.
        self.assertEqual(t["prompt"], verbatim_prompt)
        self.assertEqual(t["attachments"], attachments)
        self.assertEqual(model_fallback.guidance(t), "")

        items = model_fallback.context(t)
        self.assertEqual(len(items), 2)
        self.assertEqual(items[0]["source"], "model_fallback")
        self.assertEqual(items[0]["kind"], "fallback_handover")
        self.assertEqual(items[1]["source"], "model_fallback")
        self.assertEqual(items[1]["kind"], "fallback_partial_output")
        self.assertEqual(items[1]["data"]["text"], partial)
        # Running -> ok tool step upgraded and not duplicated into pendingSteps.
        self.assertEqual(len(items[0]["data"]["completedSteps"]), 1)
        self.assertEqual(items[0]["data"]["pendingSteps"], [])
        # Idempotent repeated calls.
        self.assertEqual(model_fallback.context(t), items)
        # Full deduplication when existing already contains the handover items.
        self.assertEqual(model_fallback.context(t, existing=items), [])
        # Partial output deduplicated when another source (e.g. history_store) already carries the same assistant text.
        history_existing = [
            {"source": "history_store", "kind": "assistant_partial", "data": {"role": "assistant", "text": partial}}
        ]
        deduped = model_fallback.context(t, existing=history_existing)
        self.assertEqual([item["kind"] for item in deduped], ["fallback_handover"])

        # Versioned request payload contains zero secrets and never leaks _fallbackProfile or prompt duplicates.
        req = build_request(
            user={"text": t["prompt"], "attachments": list(t["attachments"])},
            runtime={"provider": t["provider"], "model": t["model"], "mode": t["mode"]},
            context=items,
            capabilities={"tools": True, "images": True, "resume": True},
        )
        serialized = json.dumps(req, ensure_ascii=False)
        self.assertEqual(req["version"], 1)
        self.assertEqual(req["user"]["text"], verbatim_prompt)
        self.assertNotIn("sk-secret-token-999", serialized)
        self.assertNotIn("secret-profile-name", serialized)
        self.assertNotIn("这段是用户自己贴的示例文字", json.dumps(req["context"], ensure_ascii=False))

        # After completion, transient handover context is cleared.
        model_fallback.completed(self.client, t)
        self.assertEqual(model_fallback.context(t), [])
        self.assertIsNone(model_fallback.handover(t))

    def test_capability_insufficiency_diagnostics_and_soft_degradation(self):
        stage = self.store / "Runs" / uid()
        (stage / "base").mkdir(parents=True)
        image = self.folder / "diag.png"
        image.write_bytes(b"\x89PNG\r\n\x1a\n" + b"0" * 16)
        text_file = self.project / "one.txt"
        t = {
            "jid": stage.name,
            "sid": uid(),
            "project": str(self.project),
            "prompt": "诊断测试",
            "provider": "sim-main",
            "model": "sim-main-1",
            "effort": "high",
            "mode": "edit",
            "_mcp": True,
            "_interactive": True,
            "attachments": [
                {"kind": "image", "name": "diag.png", "path": str(image), "id": uid()},
                {"kind": "file", "name": "one.txt", "path": str(text_file), "id": uid()},
            ],
            "started": time.time(),
            "blocks": [],
            "modelFallback": {
                "order": [
                    {"provider": "sim-chat", "model": "chat-1"},
                    {"provider": "sim-tiny", "model": "tiny-1"},
                    {"provider": "sim-stateless", "model": "stateless-1"},
                ],
                "triggers": ["quota"],
                "source": "project",
            },
        }
        self.client.turns[t["jid"]] = t

        # Multi-gap hard incompatibility: sim-chat lacks tools, images AND mcp simultaneously.
        diag_chat = model_fallback.diagnose_candidate(
            self.client, t, {"provider": "sim-chat", "model": "chat-1"}, 4500
        )
        self.assertFalse(diag_chat["compatible"])
        self.assertEqual(diag_chat["missing"], ["tools", "images", "mcp"])
        self.assertIn("工具", diag_chat["reason"])
        self.assertIn("图片", diag_chat["reason"])
        self.assertIn("工具服务", diag_chat["reason"])

        # Structured capabilities from O01b-style provider_registry.capabilities():
        fake_caps = {
            "sim-stateless": {
                "tools": True,
                "images": True,
                "attachments": False,
                "mcp": True,
                "resume": False,
                "steering": False,
                "instructions": False,
                "internal_tools": False,
                "structured_tasks": False,
                "native_questions": False,
            },
            "sim-backup": {
                "tools": True,
                "images": True,
                "attachments": True,
                "mcp": True,
                "resume": True,
                "steering": True,
                "instructions": True,
                "internal_tools": True,
                "structured_tasks": True,
                "native_questions": True,
            },
        }
        with mock.patch.object(providers, "capabilities", side_effect=lambda p: fake_caps.get(p), create=True):
            # Required structured capabilities + unknown capability produce explicit diagnostics.
            t_req = dict(
                t,
                _requiredCapabilities={
                    "instructions": True,
                    "internal_tools": True,
                    "structured_tasks": True,
                    "quantum_dispatch": True,
                },
            )
            diag_req = model_fallback.diagnose_candidate(
                self.client, t_req, {"provider": "sim-stateless", "model": "stateless-1"}, 4500
            )
            self.assertFalse(diag_req["compatible"])
            self.assertIn("attachments", diag_req["missing"])
            self.assertIn("instructions", diag_req["missing"])
            self.assertIn("internal_tools", diag_req["missing"])
            self.assertIn("structured_tasks", diag_req["missing"])
            self.assertIn("quantum_dispatch", diag_req["missing"])
            self.assertIn("不支持独立指令通道", diag_req["reason"])
            self.assertIn("不支持内部调度工具", diag_req["reason"])
            self.assertIn("不支持结构化任务通道", diag_req["reason"])
            self.assertIn("未知或未声明的能力：quantum_dispatch", diag_req["reason"])

            # Soft degradation on a compatible fallback candidate (no non-image attachment, no hard caps):
            t_soft = dict(
                t,
                _mcp=False,
                attachments=[],
                phase="run",
                _step="poll",
                _attempted=True,
                _remoteError="usage limit reached",
                modelFallback={
                    "order": [
                        {"provider": "sim-chat", "model": "chat-1"},
                        {"provider": "sim-stateless", "model": "stateless-1"},
                    ],
                    "triggers": ["quota"],
                    "source": "project",
                },
            )
            self.client.turns[t_soft["jid"]] = t_soft
            all_diags = model_fallback.diagnose(self.client, t_soft, stage=stage)
            self.assertEqual([d["provider"] for d in all_diags], ["sim-chat", "sim-stateless"])
            self.assertFalse(all_diags[0]["compatible"])
            self.assertTrue(all_diags[1]["compatible"])
            degraded_codes = {row["code"] for row in all_diags[1]["degraded"]}
            self.assertTrue({"effort_adjusted", "no_steering", "no_resume", "no_instructions", "no_internal_tools"} <= degraded_codes)

            # Switching to sim-stateless records degraded diagnostics and disables _interactive!
            self.assertTrue(model_fallback.on_failure(self.client, t_soft, "failed", local=True, stage=stage))
            self.assertEqual(t_soft["provider"], "sim-stateless")
            self.assertFalse(t_soft["_interactive"])
            ho = model_fallback.handover(t_soft)
            self.assertTrue({"effort_adjusted", "no_steering", "no_resume", "no_instructions", "no_internal_tools"} <= {
                row["code"] for row in ho["degraded"]
            })
            self.assertEqual(t_soft["fallback"]["skipped"][0]["code"], "missing_tools")


if __name__ == "__main__":
    unittest.main()
