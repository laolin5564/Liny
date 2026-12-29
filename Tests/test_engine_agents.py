"""Exercise the real engine queue, checkpoints and merger with offline providers."""

from __future__ import annotations

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, LegacyProbe as Probe, bash_frames, block_call, engine, init, result, uid


class FakeLocal(FakeMini):
    """A local dispatch returns None and gets a provider-owned ID, unrelated to sid."""

    def dispatch(self, jid, sid, base, message, options):
        if options["provider"] not in ("codex", "agy", "grok", "deepseek"):
            raise AssertionError("expected a local provider")
        super().dispatch(jid, sid, base, message, options)

    def poll(self, jid, offset):
        if jid not in self.jobs:
            self.polls[jid].append(offset)
            return "missing", offset, []
        if jid in self.cancelled or jid in self.hold_from or self.frames[jid]:
            return super().poll(jid, offset)
        self.polls[jid].append(offset)
        options = self.jobs[jid]["options"]
        native = options["native"] or uid()
        start = init(native)
        start["model"] = options["model"] or options["provider"] + "-fixture"
        return "ok", offset + 150, [start, result(native, "本机模拟完成")]


class AgentRouteTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="MiniCode 本机路由 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.store = self.root / "测试记录"
        self.project = self.root / "测试项目"
        self.project.mkdir()
        self.source = self.project / "one.txt"
        self.source.write_text("original\n")
        self.sid = uid()
        self.mini = FakeMini()
        self.local = FakeLocal()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.local)
        )
        self.enterContext(
            patch.object(
                engine.provider_cli, "run", side_effect=AssertionError("offline only")
            )
        )
        self.probe = self.enterContext(
            patch.object(
                engine.provider_cli, "probe", side_effect=AssertionError("offline only")
            )
        )
        self.start()

    def start(self):
        # Preserve the detached jobs on restart, but never carry over in-memory credentials.
        self.local.deepseek_key = ""
        self.client = Probe(self.store, self.mini)
        self.addCleanup(self.client.stop)

    def configure(self, enabled, key=""):
        self.client.command(
            dict(op="configureAgents", enabled=list(enabled), deepseekKey=key)
        )

    def restart(self, enabled=None, key=""):
        self.client.stop()
        self.start()
        if enabled is not None:
            self.configure(enabled, key)
        self.client.restore()

    def message(self, **kwargs):
        return (
            dict(
                op="send",
                jid=uid(),
                sid=self.sid,
                project=str(self.project),
                prompt="检查合成项目",
                mode="ask",
                provider="codex",
            )
            | kwargs
        )

    def send(self, message):
        self.client.command(message)
        return message["jid"]

    def done(self, jid, phase="done"):
        self.client.idle()
        row = self.client.turns[jid]
        self.assertEqual(row["phase"], phase, row.get("error"))
        return row

    def checkpoint(self, jid):
        return self.store / "Runs" / jid / "turn.json"

    def dispatched_text(self, jid):
        parts = self.local.jobs[jid]["message"]["message"]["content"]
        return "\n".join(part["text"] for part in parts)

    def test_switch_quotes_only_public_messages_when_queued_turn_actually_runs(self):
        providers, key = ["deepseek", "codex"], uid()
        self.configure(providers, key)
        other = self.message(provider="deepseek", sid=uid(), prompt="旁支问题")
        self.done(self.send(other))
        file = self.root / "old-attachment.txt"
        file.write_text("附件正文")
        member = dict(provider="deepseek", botID=uid())
        first = self.message(
            **member,
            prompt='首轮问题\n"特殊字符"',
            assignment="公开分工",
            instruction="私有角色说明",
            attachments=[dict(kind="file", id=uid(), path=str(file), name=file.name)],
        )
        jid = first["jid"]
        sent = self.message(**member, steerTo=jid, prompt="送达的补充")
        rejected = self.message(**member, steerTo=jid, prompt="未送达的内容")
        self.local.steer = lambda job, mid, message: mid == sent["jid"]
        self.local.hold_from[jid] = 0
        self.send(first)
        self.client.event(jid, "run")
        self.send(sent)
        self.send(rejected)
        self.client.event(
            jid, "run", lambda t: any(b["state"] == "error" for b in t["blocks"])
        )
        queued = self.send(self.message(prompt="当前追问"))
        self.assertNotIn(queued, self.local.jobs)
        # The response and one steering receipt arrive after a restart. The
        # queued provider must never reopen the previous provider's attachment.
        self.client.stop()
        file.unlink()
        del self.local.hold_from[jid]
        frames = [
            init(jid),
            dict(type="steer_ack", id=sent["jid"], accepted=True),
            *bash_frames("私有命令", "工具输出"),
            result(jid, "出队前才生成的回复"),
        ]
        self.local.frames[jid].append(("ok", 350, frames))
        self.restart(providers, key)
        row = self.done(queued)
        self.assertEqual(row["prompt"], "当前追问")
        self.assertEqual(self.local.attempts.count(jid), 1)
        self.assertFalse(self.local.jobs[queued]["options"]["resume"])
        text = self.dispatched_text(queued)
        self.assertTrue(text.endswith(row["prompt"]))
        quoted = [
            json.loads(line) for line in text.splitlines() if line.startswith("{")
        ]
        users = "\n".join(q["text"] for q in quoted if q["role"] == "user")
        self.assertIn(first["prompt"], users)
        self.assertIn(sent["prompt"], users)
        self.assertEqual(quoted[-1]["role"], "assistant")
        for value in (first["assignment"], sent["prompt"], "出队前才生成的回复"):
            self.assertEqual(text.count(value), 1)
        self.assertLess(text.index(sent["prompt"]), text.index("出队前才生成的回复"))
        for value in (
            other["prompt"], first["instruction"], rejected["prompt"],
            "私有命令", "工具输出", file.name, "附件正文",
            jid, self.done(jid)["native"], key,
        ):
            self.assertNotIn(value, text)

    def test_switch_back_resumes_native_and_quotes_only_missing_turns(self):
        providers, key = ["deepseek", "codex"], uid()
        self.configure(providers, key)

        def ask(provider, prompt, answer, native=None):
            msg = self.message(provider=provider, prompt=prompt)
            jid = msg["jid"]
            # DeepSeek links successful job IDs. Codex keeps a stable thread.
            session = jid if provider == "deepseek" else native or uid()
            self.local.frames[jid].append(
                ("ok", 250, [init(session), result(session, answer)])
            )
            row = self.done(self.send(msg))
            opts = self.local.jobs[jid]["options"]
            self.assertEqual(opts["resume"], bool(native))
            self.assertEqual(opts["native"], native or "")
            return row["native"], self.dispatched_text(jid)

        deepseek, _ = ask("deepseek", "初始问题", "初始答案")
        codex, first = ask("codex", "追问甲", "回答甲")
        self.assertIn("初始答案", first)
        _, second = ask("codex", "追问乙", "回答乙", codex)
        for previous in ("初始问题", "初始答案", "追问甲", "回答甲"):
            self.assertNotIn(previous, second)
        failed = self.message(provider="deepseek", prompt="失败的请求")
        bad_id = failed["jid"]
        self.local.frames[bad_id].append(("interrupted", 150, [init(bad_id)]))
        self.done(self.send(failed), "error")
        self.restart(providers, key)
        _, back = ask("deepseek", "追问丙", "回答丙", deepseek)
        self.assertNotIn("初始答案", back)
        missing = ["追问甲", "回答甲", "追问乙", "回答乙"]
        for value in missing:
            self.assertEqual(back.count(value), 1)
        self.assertEqual(sorted(missing, key=back.index), missing)
        _, again = ask("codex", "追问丁", "回答丁", codex)
        for value in missing + ["初始问题", "初始答案", failed["prompt"]]:
            self.assertNotIn(value, again)
        self.assertEqual(again.count("回答丙"), 1)

    def test_change_providers_then_resume_each_native_session_after_restart(self):
        providers = ("codex", "agy", "claude", "grok", "deepseek")
        key = "synthetic-" + uid()
        self.configure(providers, key)
        prior = {}
        for provider in providers:
            jid = self.send(self.message(provider=provider))
            row = self.done(jid)
            prior[provider] = row["native"]
            local = provider != "claude"
            runner = self.local if local else self.mini
            opts = runner.jobs[jid]["options"]
            self.assertFalse(opts["resume"])
            if local:
                self.assertEqual((opts["provider"], opts["native"]), (provider, ""))
            else:
                self.assertNotIn("provider", opts)
                self.assertNotIn("native", opts)
        self.assertEqual(len(set(prior.values())), len(providers))
        self.assertNotIn(key, repr(self.client.history))
        self.restart(providers, key)
        for provider in ("agy", "grok", "deepseek", "claude", "codex"):
            jid = self.send(self.message(provider=provider, model="next-model"))
            row = self.done(jid)
            self.assertEqual(row["native"], prior[provider])
            runner = self.mini if provider == "claude" else self.local
            opts = runner.jobs[jid]["options"]
            self.assertTrue(opts["resume"])
            if runner is self.local:
                self.assertEqual(opts["native"], prior[provider])
                self.assertEqual(row["liveModel"], "next-model")
        for provider in ("codex", "deepseek"):
            separate = self.send(self.message(sid=uid(), provider=provider))
            self.assertNotIn(self.done(separate)["native"], prior.values())
            self.assertEqual(self.local.jobs[separate]["options"]["native"], "")
        self.assertEqual(len(self.mini.attempts), 2)
        self.assertEqual(len(self.local.attempts), 10)
        self.assertNotIn(key, repr(self.client.history))
        self.assertNotIn(key, repr(self.local.jobs))
        self.assertNotIn(key, repr(self.mini.jobs))
        for jid in self.client.turns:
            self.assertNotIn(key, self.checkpoint(jid).read_text())

    def test_configured_agents_filter_checks_discovery_and_dispatch(self):
        key = "synthetic-" + uid()
        self.configure(["codex", "deepseek"], key)
        self.assertEqual(self.local.deepseek_key, key)
        self.probe.side_effect = lambda provider: {"id": provider}
        api = self.enterContext(
            patch.object(engine.deepseek, "probe", return_value={"id": "deepseek"})
        )
        quota = self.enterContext(
            patch.object(
                engine.quota, "read", side_effect=lambda p, *_: {"provider": p}
            )
        )
        scan = self.enterContext(
            patch.object(engine.discovery, "scan", return_value={"kind": "discovery"})
        )
        doctor = self.enterContext(patch.object(self.mini, "doctor"))
        doctor.return_value = {"online": True}
        capture = self.enterContext(patch.object(engine.history_store, "capture"))
        for op in ("reconnect", "doctor", "discover", "providers"):
            self.client.command({"op": op})
        for provider in ("claude", "codex", "agy", "grok", "deepseek"):
            self.client.command(dict(op="quota", provider=provider))
        self.client.command(dict(op="importHistory", source="agy", sid=uid()))
        self.client.idle()
        self.probe.assert_called_once_with("codex")
        api.assert_called_once_with(key)
        self.assertCountEqual(
            [call.args for call in quota.call_args_list],
            [("codex", self.mini), ("deepseek", self.mini, key)],
        )
        scan.assert_called_once_with("codex", self.mini, self.store, [])
        doctor.assert_not_called()
        capture.assert_not_called()
        self.client.command(dict(op="providers", provider="grok"))
        self.client.command(dict(op="providers", provider="deepseek"))
        self.client.idle()
        self.assertEqual(api.call_count, 2)
        self.probe.assert_called_once_with("codex")
        self.configure(["claude"], key)
        self.assertEqual(self.local.deepseek_key, "")
        self.client.command(dict(op="reconnect"))
        self.client.idle()
        doctor.assert_called_once_with()
        self.configure([])
        for provider in ("", "claude", "codex", "agy", "grok", "deepseek"):
            with self.subTest(provider=provider), self.assertRaisesRegex(
                ValueError, "停用"
            ):
                self.send(self.message(provider=provider))
        self.configure(["deepseek"])
        with self.assertRaises(ValueError) as error:
            self.send(self.message(provider="deepseek"))
        self.assertEqual(str(error.exception), engine.deepseek.MISSING_KEY)
        self.assertFalse(self.client.turns or self.mini.attempts or self.local.attempts)

    def test_old_deepseek_checks_cannot_overwrite_a_replacement_account(self):
        old, new = uid(), uid()
        release = threading.Event()
        checking, reading = threading.Event(), threading.Event()

        def respond(key, started):
            if key == old:
                started.set()
                if not release.wait(8):
                    raise AssertionError("old query never released")
            return {"account": "new" if key == new else "old"}

        def refresh(key):
            self.configure(["deepseek"], key)
            self.client.command(dict(op="providers"))
            self.client.command(dict(op="quota", provider="deepseek"))

        self.enterContext(
            patch.object(
                engine.deepseek, "probe", side_effect=lambda k: respond(k, checking)
            )
        )
        self.enterContext(
            patch.object(
                engine.deepseek, "balance", side_effect=lambda k: respond(k, reading)
            )
        )
        try:
            refresh(old)
            self.assertTrue(checking.wait(4) and reading.wait(4))
            refresh(new)
            self.client.wait(lambda: len(self.client.history) >= 2)
        finally:
            release.set()
        self.client.idle()
        self.assertCountEqual(
            [event["kind"] for event in self.client.history], ["provider", "quota"]
        )
        for event in self.client.history:
            row = event.get("providerInfo") or event["quota"]
            self.assertEqual(row["account"], "new")

    def test_invalid_agent_configuration_preserves_previous_selection(self):
        self.configure(["codex"])
        for bad in (
            dict(enabled="agy"),
            dict(enabled=["unknown"]),
            dict(enabled=[], deepseekKey=42),
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.client.command(dict(op="configureAgents", **bad))
        self.done(self.send(self.message()))
        with self.assertRaisesRegex(ValueError, "停用"):
            self.send(self.message(provider="agy"))

    def test_disable_while_preparing_stops_before_dispatch(self):
        self.configure(["deepseek"], uid())
        with block_call(engine.changes, "capture") as started:
            jid = self.send(self.message(provider="deepseek"))
            self.assertTrue(started.wait(4))
            self.configure([])
        row = self.done(jid, "error")
        self.assertIn("停用", row["error"])
        self.assertFalse(row.get("_attempted"))
        self.assertFalse(self.local.attempts or self.mini.attempts)

    def test_disabled_restart_drains_started_jobs_without_dispatching_queued_jobs(self):
        self.configure(["deepseek", "claude"], uid())
        pairs = []
        for provider, runner in (("deepseek", self.local), ("claude", self.mini)):
            msg = self.message(provider=provider, sid=uid())
            jid = msg["jid"]
            runner.hold_from[jid] = 0
            self.send(msg)
            self.client.event(jid, "run")
            queued = self.send(self.message(provider=provider, sid=msg["sid"]))
            pairs.append((runner, jid, queued))
        self.client.stop()
        for runner, jid, _ in pairs:
            del runner.hold_from[jid]
            if runner is self.mini:
                # The mini accepted the job, but the last saved checkpoint lacks the acknowledgement.
                checkpoint = self.checkpoint(jid)
                turn = json.loads(checkpoint.read_bytes())
                turn.update(phase="upload", _step="upload", accepted=0)
                engine.atomic_json(checkpoint, turn)
        # The managed engine receives its switches before it sees the restored queues.
        self.restart([])
        for runner, jid, queued in pairs:
            self.done(jid)
            self.assertIn("停用", self.done(queued, "error")["error"])
            self.assertFalse(runner.cancellations)
        self.restart(["deepseek", "claude"], uid())
        for runner, jid, queued in pairs:
            self.done(queued, "error")
            self.assertEqual(runner.attempts, [jid])

    def test_legacy_claude_record_and_blank_provider_recover_existing_job(self):
        for blank in (False, True):
            with self.subTest(blank=blank):
                sid = uid()
                msg = self.message(sid=sid)
                del msg["provider"]
                jid = msg["jid"]
                self.mini.hold_from[jid] = 0
                self.send(msg)
                self.client.event(jid, "run")
                self.client.stop()
                path = self.checkpoint(jid)
                record = json.loads(path.read_bytes())
                for field in (
                    "provider",
                    "botID",
                    "botName",
                    "groupID",
                    "_instruction",
                ):
                    record.pop(field, None)
                if blank:
                    record["provider"] = ""
                engine.atomic_json(path, record)
                del self.mini.hold_from[jid]
                self.restart()
                self.done(jid)
                follow = self.send(self.message(provider="", sid=sid))
                self.assertEqual(self.done(follow)["provider"], "claude")
                self.assertTrue(self.mini.jobs[follow]["options"]["resume"])
                self.assertEqual(self.mini.attempts.count(jid), 1)
        self.assertFalse(self.local.attempts)

    def test_bot_instructions_are_private_and_group_ids_follow_the_right_ui_rows(self):
        group = uid()
        bots = [
            self.message(
                provider=provider,
                groupID=group,
                botID=uid(),
                botName=name,
                instruction="仅此成员的说明_" + provider,
                assignment="分工_" + provider,
            )
            for provider, name in (
                ("codex", "本机审查"),
                ("claude", "远端分析"),
                ("agy", "本机实现"),
            )
        ]
        for msg in bots:
            self.send(msg)
        self.client.idle()
        history = list(self.client.history)
        self.restart()
        self.client.idle()
        history.extend(self.client.history)
        for msg in bots:
            jid = msg["jid"]
            runner = self.mini if msg["provider"] == "claude" else self.local
            parts = runner.jobs[jid]["message"]["message"]["content"]
            text = "".join(b["text"] for b in parts)
            self.assertEqual(text.count(msg["instruction"]), 1)
            self.assertTrue(text.endswith(msg["prompt"]))
            self.assertNotIn(
                msg["instruction"], json.dumps(history, ensure_ascii=False)
            )
            for other in bots:
                if msg is not other:
                    self.assertNotIn(other["instruction"], text)
            rows = [
                e["turn"]
                for e in history
                if e["kind"] == "turn" and e["turn"]["jid"] == jid
            ]
            self.assertGreaterEqual(sum(t["phase"] == "done" for t in rows), 2)
            for row in rows:
                for k in ("provider", "botID", "botName", "groupID", "prompt", "assignment"):
                    self.assertEqual(row[k], msg[k])
                self.assertFalse(any(k.startswith("_") for k in row))

    def test_ask_ignores_edits_and_chat_can_run_without_a_project(self):
        ask = self.message(provider="grok")
        self.local.edits[ask["jid"]]["one.txt"] = b"never apply\n"
        row = self.done(self.send(ask))
        self.assertEqual((row["files"], row["written"], row["merge"]), ([], [], "none"))
        self.assertEqual(self.source.read_text(), "original\n")
        chat = self.store / "Chat"
        chat.mkdir()
        jid = self.send(self.message(provider="agy", sid=uid(), project=str(chat)))
        self.assertEqual(self.done(jid)["fileCount"], 0)
        self.assertEqual(self.local.jobs[jid]["files"], {})
        self.assertFalse(self.local.downloads or self.mini.attempts)
        self.assertCountEqual(self.local.cleanups, [ask["jid"], jid])

    def test_agent_auto_edit_manual_undo_and_redo_do_not_invoke_models(self):
        for mode, auto, provider in (("agent", True, "codex"), ("edit", False, "agy")):
            with self.subTest(mode=mode, auto=auto):
                msg = self.message(provider=provider, mode=mode, auto=auto)
                jid = msg["jid"]
                self.local.edits[jid] = {
                    "one.txt": b"changed\n",
                    "src/new.txt": b"added\n",
                }
                row = self.done(self.send(msg))
                self.assertEqual(self.local.jobs[jid]["options"]["mode"], mode)
                self.assertEqual(row["merge"], "applied" if auto else "preview")
                if not auto:
                    self.assertEqual(self.source.read_text(), "original\n")
                    self.client.command({"op": "apply", "jid": jid})
                    self.assertEqual(self.done(jid)["merge"], "applied")
                self.assertEqual(self.source.read_text(), "changed\n")
                self.assertTrue((self.project / "src/new.txt").exists())
                self.restart()
                for action, merge in (
                    ("undo", "reverted"),
                    ("apply", "applied"),
                    ("undo", "reverted"),
                ):
                    self.client.command({"op": action, "jid": jid})
                    self.assertEqual(self.done(jid)["merge"], merge)
                self.assertEqual(self.source.read_text(), "original\n")
                self.assertFalse((self.project / "src/new.txt").exists())
                self.assertEqual(self.local.attempts.count(jid), 1)
                self.assertEqual(self.local.downloads.count(jid), 1)
        self.assertFalse(self.mini.attempts or self.mini.cleanups)

    def test_restart_drains_partial_local_stream_and_queued_provider_once(self):
        msg = self.message()
        jid, native = msg["jid"], uid()
        self.local.frames[jid].extend(
            [
                ("running", 302, [init(native)]),
                ("ok", 590, [result(native, "完成回收")]),
            ]
        )
        self.local.hold_from[jid] = 302
        self.send(msg)
        queued = self.send(self.message(provider="grok"))
        self.client.event(jid, "run", where=lambda t: bool(t["native"]))
        self.assertNotIn(queued, self.local.attempts)
        self.client.stop()
        self.assertEqual(json.loads(self.checkpoint(jid).read_bytes())["_offset"], 302)
        del self.local.hold_from[jid]
        self.restart()
        self.done(queued)
        self.assertEqual(self.done(jid)["blocks"][-1]["body"], "完成回收")
        self.assertEqual(self.local.polls[jid].count(0), 1)
        self.assertEqual(self.local.polls[jid][-1], 302)
        self.assertEqual(self.local.attempts, [jid, queued])
        self.assertFalse(self.local.jobs[queued]["options"]["resume"])
        self.assertFalse(self.mini.attempts)

    def test_restart_after_dispatch_attempt_never_resends_or_reloads_attachments(self):
        # Simulate a crash between the durable attempted marker and the first
        # acknowledged poll, both with and without a surviving worker.
        for delivered in (True, False):
            with self.subTest(delivered=delivered):
                msg = self.message(sid=uid())
                jid = msg["jid"]
                turn = engine.new_turn(msg, self.store)
                turn.update(
                    phase="upload", _step="upload", _attempted=True, _resume=False
                )
                path = self.checkpoint(jid)
                path.parent.mkdir()
                (path.parent / "base").mkdir()
                if delivered:
                    self.local.dispatch(
                        jid,
                        msg["sid"],
                        path.parent / "base",
                        {},
                        dict(provider="codex", model="", native=""),
                    )
                turn["attachments"] = [
                    dict(
                        id=uid(),
                        kind="file",
                        name="gone",
                        path=str(self.root / "removed"),
                    )
                ]
                engine.atomic_json(path, turn)
                self.restart()
                row = self.done(jid, "done" if delivered else "error")
                self.assertEqual(self.local.attempts.count(jid), int(delivered))
                self.assertEqual(self.local.polls[jid], [0])
                if not delivered:
                    self.assertNotIn("Claude", row["error"])
                    self.assertIn("未自动重发", row["error"])
        self.assertFalse(self.mini.attempts)

    def test_local_failure_does_not_poison_another_agent_or_native_resume(self):
        previous = self.done(self.send(self.message()))["native"]
        fail = self.message(mode="agent")
        jid = fail["jid"]
        error = "本机模拟智能体暂未登录。"
        self.local.frames[jid].append(
            (
                "interrupted",
                53,
                [init(uid()), dict(type="result", is_error=True, result=error)],
            )
        )
        self.send(fail)
        success = self.send(self.message(provider="agy"))
        again = self.send(self.message())
        row = self.done(jid, "error")
        self.assertEqual(row["error"], error)
        self.assertNotIn("Claude", row["error"])
        self.assertFalse(row["recoverable"])
        self.done(success)
        self.assertFalse(self.local.jobs[success]["options"]["resume"])
        self.assertEqual(self.done(again)["native"], previous)
        self.assertEqual(self.local.jobs[again]["options"]["native"], previous)
        self.assertFalse(self.local.downloads or self.mini.attempts)
        self.assertEqual(self.local.attempts.count(jid), 1)

    def test_only_retry_failed_local_download_on_recover(self):
        msg = self.message(mode="agent", provider="grok")
        jid = msg["jid"]
        self.local.edits[jid]["one.txt"] = b"recovered\n"
        self.local.fail_download[jid].append(RuntimeError("合成测试目录不可用"))
        self.assertTrue(self.done(self.send(msg), "error")["recoverable"])
        self.assertFalse(self.local.cleanups)
        self.restart()
        self.client.command(dict(op="recover", jid=jid))
        self.assertEqual(self.done(jid)["merge"], "applied")
        self.assertEqual(self.source.read_text(), "recovered\n")
        self.assertEqual(self.local.downloads, [jid, jid])
        self.assertEqual(self.local.attempts, [jid])
        self.assertEqual(self.local.cleanups, [jid])
        self.assertFalse(self.mini.attempts)

    def test_local_cancellation_never_stops_queued_mini(self):
        first = self.message(provider="grok")
        jid = first["jid"]
        self.local.hold_from[jid] = 0
        self.send(first)
        self.client.event(jid, "run")
        queued = self.send(self.message(provider="claude"))
        self.client.command(dict(op="cancel", jid=jid))
        self.done(jid, "cancelled")
        self.done(queued)
        self.assertEqual(self.local.cancellations, [jid])
        self.assertEqual(self.mini.attempts, [queued])
        self.assertFalse(self.mini.cancellations)
        self.assertFalse(self.mini.jobs[queued]["options"]["resume"])

    def test_one_unavailable_provider_does_not_block_the_others(self):
        ready = threading.Event()

        def probe(key):
            if key == "agy":
                if not ready.wait(6):
                    raise AssertionError("provider queries did not run independently")
            return dict(
                id=key,
                title=key,
                available=key != "agy",
                models=[],
                version="test",
                message="登录" if key == "agy" else "",
            )

        self.probe.side_effect = probe
        self.client.command({"op": "providers"})
        try:
            self.client.wait(
                lambda: sum(e["kind"] == "provider" for e in self.client.history) >= 2
            )
        finally:
            ready.set()
        self.client.idle()
        rows = {
            e["providerInfo"]["id"]: e["providerInfo"]
            for e in self.client.history
            if e["kind"] == "provider"
        }
        self.assertEqual(
            {k: v["available"] for k, v in rows.items()},
            {"codex": True, "agy": False, "grok": True},
        )
        self.assertFalse(self.mini.attempts or self.local.attempts)

    def test_exception_completes_only_the_failing_provider_check_and_allows_retry(self):
        self.configure(["codex"])
        self.probe.side_effect = [RuntimeError("fixture-private"), dict(
            id="codex", title="Codex", available=True, authState="official",
            models=[], version="", message="已登录",
        )]
        for expected in (False, True):
            self.client.command({"op":"providers", "provider":"codex"})
            self.client.idle()
            events = [e for e in self.client.history if e["kind"] == "provider"]
            row = events[-1]["providerInfo"]
            self.assertEqual(row["id"], "codex")
            self.assertIs(row["available"], expected)
            self.assertEqual(row["authState"], "official" if expected else "unknown")
            self.assertNotIn("fixture-private", str(self.client.history))

    def test_provider_model_and_bot_fields_checked_before_dispatch(self):
        for bad in (
            {"provider": "unsupported"},
            {"provider": False},
            {"provider": []},
            {"provider": "agy", "model": "claude-opus-5-6"},
            {"botID": "bad"},
            {"botName": 1},
            {"groupID": "../bad"},
            {"instruction": {}},
            {"assignment": []},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.send(self.message(**bad))
        self.assertFalse(self.local.attempts or self.mini.attempts)
        # Every level offered by the CLI adapter must pass engine validation.
        for effort in engine.provider_cli.EFFORTS:
            row = engine.new_turn(self.message(effort=effort), self.store)
            self.assertEqual(row["effort"], effort)
        for effort in ("minimal", "ultra", "none"):
            jid = self.send(self.message(effort=effort))
            self.done(jid)
            self.assertEqual(self.local.jobs[jid]["options"]["effort"], effort)


if __name__ == "__main__":
    unittest.main()
