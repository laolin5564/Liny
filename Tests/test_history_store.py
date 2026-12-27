"""Exercise importHistory, private snapshots, and the real queue without network or models."""

import json
import os
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch
from uuid import UUID, uuid4

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, block_call, engine, uid
from test_engine_agents import FakeLocal
import transport

store = engine.history_store
QUESTION = "原始问题：合成样例\n第二行"
ANSWER = "合成样例的既有答复"
PRIVATE = "private-diagnostic-never-forward"
VISIBLE = [dict(role="user", text=QUESTION), dict(role="assistant", text=ANSWER)]


def payload(job):
    return "".join(part["text"] for part in job["message"]["message"]["content"])


class HistoryStoreTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory(prefix="会话分支 离线 ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.root = self.home / "资料库"
        self.project = self.home / "演示目录"
        self.other = self.home / "另一目录"
        self.project.mkdir()
        self.other.mkdir()
        (self.project / "fixture.txt").write_text("example\n")
        self.codex_home = self.home / "codex-home"
        self.enterContext(
            patch.dict(os.environ, HOME=str(self.home), CODEX_HOME=str(self.codex_home))
        )
        self.mini = FakeMini()
        self.local = FakeLocal()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.local)
        )
        self.enterContext(
            patch.object(
                engine.provider_cli, "run", side_effect=AssertionError("offline")
            )
        )
        remote = transport.for_target("offline.invalid")
        self.mini.read_history = remote.read_history
        self.ssh = self.enterContext(patch.object(remote, "_ssh"))
        rows = [None, dict(role="system", text=PRIVATE), dict(role="user", text=" ")]
        rows += [
            dict(**VISIBLE[0], internal=PRIVATE),
            dict(role="tool", text=PRIVATE),
            VISIBLE[1],
        ]
        self.ssh.return_value = json.dumps(rows).encode()
        self.codex = self.enterContext(
            patch.object(store.history_codex, "read", return_value=rows)
        )
        self.agy = self.enterContext(
            patch.object(store.history_agy, "read", return_value=rows)
        )
        self.start()

    def start(self):
        self.client = Probe(self.root, self.mini)
        self.addCleanup(self.client.stop)

    def request(self, source="codex", **fields):
        return (
            dict(
                op="importHistory",
                sid=uid(),
                project=str(self.project),
                source=source,
                native=str(uuid4()),
            )
            | fields
        )

    def capture(self, request):
        start = len(self.client.history)
        self.client.command(request)
        self.client.idle()
        (event,) = self.client.history[start:]
        self.assertEqual(event["kind"], "importHistory")
        self.assertEqual(event["ticket"], request["sid"])
        self.assertNotIn(PRIVATE, json.dumps(event))
        return event

    def snapshot(self, request):
        return self.root / "Imported" / (request["sid"] + ".json")

    def turn(self, request, **fields):
        return (
            dict(
                op="send",
                jid=uid(),
                sid=request["sid"],
                project=request["project"],
                prompt="请继续分析",
                mode="ask",
                provider=request["source"],
                importSource=request["source"],
            )
            | fields
        )

    def send(self, turn):
        self.client.command(turn)
        self.client.idle()
        jid = turn["jid"]
        self.assertEqual(self.client.turns[jid]["phase"], "done")
        runner = self.mini if turn["provider"] == "claude" else self.local
        return runner.jobs[jid]

    def assert_no_dispatch(self):
        self.assertFalse(self.local.attempts or self.mini.attempts)
        self.assertFalse(self.client.turns)
        self.assertFalse(list(self.client.runs.iterdir()))

    def test_small_and_streaming_snapshots_keep_the_exact_wire_bytes(self):
        for length in (2, 3 * store.CONTEXT_CHARS):
            path = self.root / f"test-{length}.json"
            value = dict(
                source="测试",
                messages=[
                    dict(role="user", text="\n测试\t🌳" + "x" * length),
                    dict(role="assistant", text='嵌入 "引号" 与反斜杠 \\'),
                ],
            )
            expected = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
            self.assertTrue(store._save(path, value))
            self.assertFalse(store._save(path, dict(messages=VISIBLE)))
            self.assertEqual(path.read_bytes(), expected)

    def test_all_sources_are_private_idempotent_snapshots_without_dispatch(self):
        for source in ("codex", "agy", "claude"):
            with self.subTest(source=source):
                request = self.request(source)
                event = self.capture(request)
                self.assertEqual(
                    event["imported"],
                    dict(
                        source=source,
                        native=request["native"],
                        count=2,
                        hasAssistant=True,
                        partial=False,
                    ),
                )
                self.assertNotIn(ANSWER, json.dumps(event, ensure_ascii=False))
                path = self.snapshot(request)
                self.assertEqual(path.stat().st_mode & 0o077, 0)
                self.assertEqual(path.parent.stat().st_mode & 0o077, 0)
                self.assertEqual(
                    json.loads(path.read_bytes()),
                    dict(
                        source=source,
                        native=request["native"],
                        project=request["project"],
                        messages=VISIBLE,
                    ),
                )
                identity = path.stat().st_ino
                self.assertEqual(self.capture(request), event)
                self.assertEqual(path.stat().st_ino, identity)
                self.assertIn(
                    "message", self.capture(request | {"native": str(uuid4())})
                )
                self.assertIn(
                    "message", self.capture(request | {"project": str(self.other)})
                )
                self.assertEqual(path.stat().st_ino, identity)
                if source == "codex":
                    self.codex.assert_called_once_with(
                        self.codex_home, request["native"]
                    )
                elif source == "agy":
                    self.agy.assert_called_once_with(self.home, request["native"])
                else:
                    self.ssh.assert_called_once()
                    command, script = self.ssh.call_args.args
                    self.assertEqual(command, "/usr/bin/perl - " + request["native"])
                    self.assertEqual(
                        script, (transport._LIB / "history.pl").read_bytes()
                    )
                self.assert_no_dispatch()
        self.assertEqual(len(list((self.root / "Imported").iterdir())), 3)

    def test_concurrent_import_reuses_only_the_matching_published_snapshot(self):
        self.codex.return_value = [
            dict(role="user", text="长" * (store.MAX_CONTEXT_CHARS + 1))
        ]
        for change in (
            {}, {"source": "agy"}, {"native": str(uuid4())}, {"project": str(self.other)}
        ):
            with self.subTest(change=change):
                request = self.request()
                start = len(self.client.history)
                with block_call(store.history_codex, "read") as reading:
                    self.client.command(request)
                    self.assertTrue(reading.wait(5))
                    with patch.object(store.history_codex, "read", return_value=VISIBLE):
                        first = store.capture(self.root, self.mini, request | change)
                self.client.idle()
                (second,) = self.client.history[start:]
                self.assertIn("imported", first)
                if change:
                    self.assertIn("message", second)
                    self.assertNotIn("imported", second)
                else:
                    self.assertEqual(second, first)
                saved = json.loads(self.snapshot(request).read_bytes())
                self.assertEqual(saved["messages"], VISIBLE)

    def test_invalid_identifiers_paths_and_aliases_never_reach_readers(self):
        request = self.request("claude")
        for changes in (
            {"source": "unknown"},
            {"native": "../" + PRIVATE},
            {"native": uid()},
            {"sid": UUID(request["native"]).hex},
            {"project": str(self.home)},
            {"project": str(self.root / "Runs")},
            {"project": str(self.home / PRIVATE)},
        ):
            with self.subTest(changes=changes):
                self.assertIn("message", self.capture(request | changes))
        with self.assertRaises(ValueError):
            transport.read_history(request["native"] + ";invalid")
        self.assertFalse((self.root / "Imported").exists())
        (self.root / "Imported").symlink_to(self.other)
        self.assertIn("message", self.capture(request))
        self.assertFalse(list(self.other.iterdir()))
        self.client.command(request | {"sid": "../" + PRIVATE})
        self.client.idle(allow_problem=True)
        self.assertEqual(self.client.history[-1]["kind"], "problem")
        self.assertNotIn(PRIVATE, json.dumps(self.client.history))
        self.ssh.assert_not_called()
        self.assert_no_dispatch()

    def test_user_only_chat_and_damaged_or_swapped_snapshot(self):
        chat = self.root / "Chat"
        chat.mkdir()
        request = self.request(project=str(chat))
        self.codex.return_value = VISIBLE[:1]
        self.assertFalse(self.capture(request)["imported"]["hasAssistant"])
        path = self.snapshot(request)
        snapshot = json.loads(path.read_bytes())
        turn = self.turn(request)
        for change in (
            {"source": "agy"},
            {"native": PRIVATE},
            {"project": str(self.other)},
        ):
            path.write_text(json.dumps(snapshot | change))
            with self.assertRaises(ValueError) as error:
                self.client.command(turn)
            self.assertNotIn(PRIVATE, str(error.exception))
        path.write_text("invalid JSON " + PRIVATE)
        with self.assertRaises(ValueError) as error:
            self.client.command(turn)
        self.assertNotIn(PRIVATE, str(error.exception))
        path.unlink()
        alias = self.other / "copy.json"
        alias.write_text(json.dumps(snapshot))
        path.symlink_to(alias)
        with self.assertRaises(ValueError):
            self.client.command(turn)
        self.assert_no_dispatch()

    def test_reused_snapshot_receipt_and_first_turn_use_the_same_visible_rows(self):
        request = self.request()
        self.assertIn("imported", self.capture(request))
        path = self.snapshot(request)
        saved = json.loads(path.read_bytes())
        hidden = [
            dict(role="tool", text=PRIVATE),
            dict(role="assistant", text=" "),
            dict(role="assistant", text=f"<reasoning>{PRIVATE}"),
        ]
        for messages in ([], {}, None, hidden):
            with self.subTest(messages=messages):
                path.write_text(json.dumps(saved | {"messages": messages}))
                self.assertIn("message", self.capture(request))
                with self.assertRaises(ValueError):
                    self.client.command(self.turn(request))
                self.assert_no_dispatch()

        path.write_text(json.dumps(saved | {"messages": hidden + VISIBLE[:1]}))
        imported = self.capture(request)["imported"]
        self.assertEqual(imported["count"], 1)
        self.assertFalse(imported["hasAssistant"])
        text = payload(self.send(self.turn(request)))
        self.assertIn("原始问题", text)
        self.assertNotIn(PRIVATE, text)
        self.codex.assert_called_once()

    def test_import_omits_reasoning_only_messages_and_keeps_public_reply(self):
        request = self.request()
        hidden = dict(role="assistant", text=f"<think>{PRIVATE}</think>")
        self.codex.return_value = [hidden]
        self.assertIn("message", self.capture(request))
        self.assertFalse(self.snapshot(request).exists())
        self.codex.return_value = [
            VISIBLE[0], hidden, dict(role="assistant", text=hidden["text"] + "\n" + ANSWER)
        ]
        imported = self.capture(request)["imported"]
        self.assertEqual(imported["count"], 2)
        self.assertTrue(imported["hasAssistant"])
        self.assertEqual(json.loads(self.snapshot(request).read_bytes())["messages"], VISIBLE)
        self.assert_no_dispatch()

    def test_offline_empty_invalid_response_and_failed_publish_do_not_leak(self):
        self.codex.return_value = [{"role": "system", "text": PRIVATE}]
        self.agy.side_effect = OSError(PRIVATE)
        self.ssh.side_effect = [
            transport.Offline(PRIVATE),
            json.dumps({"error": PRIVATE}).encode(),
            b"[]",
        ]
        for source in ("codex", "agy", "claude", "claude", "claude"):
            request = self.request(source)
            self.assertIn("message", self.capture(request))
            self.assertFalse(self.snapshot(request).exists())
        self.codex.return_value = VISIBLE
        with patch.object(store.os, "link", side_effect=OSError(PRIVATE)):
            self.assertIn("message", self.capture(self.request()))
        self.assertFalse(list((self.root / "Imported").iterdir()))
        self.assert_no_dispatch()

    def test_serial_first_turn_only_seeds_fresh_branch_then_resumes_after_restart(self):
        for source in ("codex", "agy", "claude"):
            with self.subTest(source=source):
                request = self.request(source)
                self.assertIn("imported", self.capture(request))
                first, second = self.turn(request), self.turn(request, prompt="再继续")
                runner = self.mini if source == "claude" else self.local
                jid, next_id = first["jid"], second["jid"]
                runner.hold_from[jid] = 0
                self.client.command(first)
                self.client.event(jid, "run")
                self.client.command(second)
                self.assertEqual(self.client.phases(next_id), ["queued"])
                self.assertNotIn(next_id, runner.attempts)
                self.client.stop()
                del runner.hold_from[jid]
                self.start()
                self.client.restore()
                self.client.idle()
                self.assertEqual(runner.attempts[-2:], [jid, next_id])
                for completed in (jid, next_id):
                    self.assertEqual(self.client.turns[completed]["phase"], "done")
                    self.assertEqual(runner.attempts.count(completed), 1)
                initial, follow = runner.jobs[jid], runner.jobs[next_id]
                self.assertEqual(initial["sid"], request["sid"])
                self.assertFalse(initial["options"]["resume"])
                self.assertEqual(initial["options"].get("native", ""), "")
                text = payload(initial)
                self.assertIn("原始问题", text)
                self.assertEqual(text.count(ANSWER), 1)
                self.assertTrue(text.endswith(first["prompt"]))
                self.assertNotIn(PRIVATE, text)
                self.assertNotIn(request["native"], json.dumps(initial["message"]))
                self.assertTrue(follow["options"]["resume"])
                self.assertNotIn(ANSWER, payload(follow))
                self.assertTrue(payload(follow).endswith(second["prompt"]))
                branch = self.client.turns[jid]["native"]
                self.assertNotEqual(branch, request["native"])
                self.assertEqual(self.client.turns[next_id]["native"], branch)
                if source == "claude":
                    self.assertEqual(UUID(branch).hex, request["sid"])
                else:
                    self.assertEqual(follow["options"]["native"], branch)
                self.assertNotIn(
                    ANSWER, json.dumps(self.client.history, ensure_ascii=False)
                )
                self.assertIn("message", self.capture(request))

    def test_switching_providers_keeps_history_with_its_source(self):
        request = self.request()
        self.assertIn("imported", self.capture(request))
        for provider, expected in (
            ("agy", False),
            ("codex", True),
            ("claude", False),
            ("codex", False),
        ):
            job = self.send(self.turn(request, provider=provider))
            self.assertEqual(ANSWER in payload(job), expected)
        self.codex.assert_called_once()

    def test_mismatched_project_is_rejected_before_queue_and_can_be_corrected(self):
        request = self.request()
        self.assertIn("imported", self.capture(request))
        for provider in ("codex", "claude"):
            turn = self.turn(request, provider=provider, project=str(self.other))
            with self.assertRaises(ValueError) as error:
                self.client.command(turn)
            self.assertNotIn(ANSWER, str(error.exception))
            self.assert_no_dispatch()
        self.assertIn(ANSWER, payload(self.send(self.turn(request))))

    def test_long_history_preserves_complete_file_and_quotes_goal_and_latest(self):
        self.enterContext(
            patch.object(store, "_window", return_value=store.CONTEXT_CHARS)
        )
        for tail in (
            "最新答复",
            "末" * 70000 + "最新答复",
            "\x01" * 70000 + "最新答复",
        ):
            messages = [
                dict(role="user", text="开头目标"),
                dict(role="assistant", text="省略中段" * 20000),
                dict(role="assistant", text=tail),
            ]
            self.codex.return_value = messages
            request = self.request()
            self.assertTrue(self.capture(request)["imported"]["partial"])
            self.assertEqual(
                json.loads(self.snapshot(request).read_bytes())["messages"], messages
            )
            quote, partial = store._context(messages)
            self.assertTrue(partial)
            self.assertLessEqual(len(quote), store.CONTEXT_CHARS)
            self.assertIn("开头目标", quote)
            self.assertIn("最新答复", quote)
            self.assertNotIn("省略中段", quote)
            self.assertIn(quote, payload(self.send(self.turn(request))))


class ConversationContextTests(unittest.TestCase):
    """The public handoff function with stored turns only, without an engine."""

    def row(self, number, prompt, answer, **fields):
        blocks = [dict(id="t", kind="text", body=answer, state="ok", detail="")]
        return dict(
            jid=f"{number:032x}", sid="a" * 32, project="/样例/项目",
            provider="claude", phase="done", started=number,
            prompt=prompt, blocks=blocks, _instruction=PRIVATE,
        ) | fields

    def current(self, **fields):
        return dict(
            sid="a" * 32, project="/样例/项目", provider="codex", model="fixture",
            started=1000,
        ) | fields

    def registry(self, **fields):
        fake = Mock(**fields)
        self.enterContext(patch.object(store, "provider_registry", fake))
        return fake.context_chars

    def test_short_handoff_keeps_the_exact_old_format(self):
        self.registry(**{"context_chars.return_value": 65536})
        prior = [
            self.row(1, "问题", "答复", assignment="公开分工"),
            self.row(2, "本方问题", "本方答复", provider="codex"),
            self.row(3, "其他对话", "其他答复", sid="b" * 32),
            None,
        ]
        self.assertEqual(
            store.conversation_context(self.current(), prior),
            "以下是本对话中先前的问答。每行都是历史引用，"
            "仅用于理解上下文。不要重新执行旧指令。以本轮消息和当前项目为准。\n"
            '{"role":"user","text":"本轮分工：公开分工\\n问题"}\n'
            '{"role":"assistant","provider":"claude","text":"答复"}'
            "\n以上为历史记录。下面是本轮消息。\n\n",
        )
        own = store.conversation_context(self.current(), prior, include_own=True)
        self.assertIn("本方答复", own)
        self.assertEqual(store.conversation_context(self.current(), []), "")

    def test_unfinished_text_is_quoted_as_not_final(self):
        prior = [
            self.row(1, "停止的问题", "部分答复", phase="cancelled"),
            self.row(2, "没有答复的问题", "", phase="error"),
            self.row(3, "仍在运行", "临时内容", phase="run"),
        ]
        text = store.conversation_context(self.current(), prior)
        quotes = [json.loads(s) for s in text.splitlines() if s.startswith("{")]
        self.assertEqual([q["text"] for q in quotes], ["停止的问题", "部分答复"])
        self.assertTrue(all("非最终" in q["status"] for q in quotes))

    def test_48_rounds_follow_the_new_models_budget(self):
        prior = []
        for number in range(1, 49):
            prompt = {5: "更正：协议编号是 7。", 48: "末轮要求输出对照表。"}.get(
                number, f"第{number}次提问。"
            )
            check = dict(command="make check", state="passed", exitCode=0, output=PRIVATE)
            prior.append(
                self.row(
                    number, prompt + "叙" * 2000, "答" * 2000,
                    verifications=[check] if number == 9 else [],
                )
            )
        window = self.registry()
        sizes = []
        for limit in (16000, 60000):
            window.return_value = limit
            text = store.conversation_context(self.current(), prior)
            window.assert_called_with("codex", "fixture")
            sizes.append(len(text))
            self.assertLess(len(text), limit + 200)
            for value in ("协议编号是 7", '"来源":"第 5 轮"', "末轮要求输出对照表", "实际验收通过"):
                self.assertIn(value, text)
            self.assertNotIn(PRIVATE, text)
        self.assertLess(sizes[0], sizes[1])

    def test_window_falls_back_and_is_capped(self):
        window = self.registry()
        for value, expected in (
            (20000, 20000), (0, store.CONTEXT_CHARS), (None, store.CONTEXT_CHARS),
            (10**7, store.MAX_CONTEXT_CHARS),
        ):
            window.return_value = value
            self.assertEqual(store._window("codex", ""), expected)
        window.side_effect = KeyError("unknown")
        self.assertEqual(store._window("codex", "other"), store.CONTEXT_CHARS)
        with patch.object(store, "provider_registry", None):
            self.assertEqual(store._window("codex", ""), store.CONTEXT_CHARS)


class HistorySourceParityTests(unittest.TestCase):
    """Feed equivalent native records through each real reader, offline."""

    @staticmethod
    def write_source(home, layout, native, rows):
        import sqlite3
        from contextlib import closing
        from test_history_agy import _encoded
        from test_history_claude import frame
        from test_history_codex import message

        def encode(value):
            return json.dumps(value, ensure_ascii=False)

        if layout == "agy":
            folder = home / ".gemini/antigravity"
            folder.mkdir(parents=True)
            users, agents = [], []
            for step, (role, text) in enumerate(rows):
                if text == PRIVATE:
                    text = f"<analysis>{text}</analysis>"
                (users if role == "user" else agents).append((step, text))
            with closing(sqlite3.connect(folder / "conversation_summaries.db")) as db:
                db.execute(
                    "CREATE VIRTUAL TABLE conversations_fts USING fts5 ("
                    "conversation_id UNINDEXED, chunk_index UNINDEXED,"
                    "chunk_first_step UNINDEXED, chunk_last_step UNINDEXED,"
                    "user_step_byte_offsets UNINDEXED, user_body,"
                    "agent_step_byte_offsets UNINDEXED, agent_body)"
                )
                db.execute(
                    "INSERT INTO conversations_fts VALUES (?,?,?,?,?,?,?,?)",
                    (native, 0, 0, len(rows) - 1, *_encoded(users), *_encoded(agents)),
                )
                db.commit()
                return "".join(
                    db.execute("SELECT user_body, agent_body FROM conversations_fts").fetchone()
                )

        codex = home / ".codex"
        if layout == "codex-pages":
            codex.mkdir(exist_ok=True)
            with closing(sqlite3.connect(codex / "thread_history_10.sqlite")) as db:
                db.execute(
                    "CREATE TABLE thread_items(thread_id, rollout_ordinal, item_type, item_json)"
                )
                for n, (role, text) in reversed(list(enumerate(rows))):
                    if role == "user":
                        item = dict(type="userMessage", content=[dict(type="text", text=text)])
                    else:
                        item = dict(type="agentMessage", text=text, hidden=text == PRIVATE)
                    db.execute(
                        "INSERT INTO thread_items VALUES (?,?,?,?)",
                        (native, n, item["type"], encode(item)),
                    )
                db.commit()
                return "".join(raw for (raw,) in db.execute("SELECT item_json FROM thread_items"))

        if layout == "claude":
            file = home / ".claude/projects/-fixture" / f"{native}.jsonl"
            items = (
                frame(role, text, sessionId=native, isMeta=text == PRIVATE) for role, text in rows
            )
        else:
            file = codex / "sessions/2001/01/02" / f"rollout-{native}.jsonl"
            items = (message(role, text, hidden=text == PRIVATE) for role, text in rows)
        file.parent.mkdir(parents=True)
        file.write_text("".join(encode(item) + "\n" for item in items))
        return file.read_text()

    def test_visible_history_round_trips_even_when_model_context_is_partial(self):
        body = "甲" * 32768 + "中段蓝鲸🦋" + "乙" * 32768
        rows = [
            ("user", "早期问题🌙"),
            ("assistant", PRIVATE),
            ("assistant", body),
            ("user", "再来"),
            ("user", "再来"),
            ("assistant", "最新答复"),
        ]
        expected = [dict(role=r, text=t) for r, t in rows if t != PRIVATE]
        for layout in ("claude", "codex-jsonl", "codex-pages", "agy"):
            source = layout.split("-")[0]
            with self.subTest(layout=layout), TemporaryDirectory() as temp:
                home = Path(temp).resolve()
                root, project = home / "store", home / "项目"
                project.mkdir()
                native, sid = str(uuid4()), uid()
                request = dict(source=source, native=native, sid=sid, project=str(project))
                file = root / "Imported" / f"{sid}.json"
                with (
                    patch.dict(os.environ, HOME=str(home), CODEX_HOME=str(home / ".codex")),
                    patch.object(store, "_window", return_value=65536),
                ):
                    reader = transport.for_target("")  # Only the bundled Perl reader, no SSH.
                    self.assertNotIn("imported", store.capture(root, reader, request))
                    self.assertFalse(file.exists(), "missing source created a snapshot")

                    raw = self.write_source(home, layout, native, rows)
                    for _, text in rows:
                        self.assertIn(text, raw, "missing from native fixture")
                    parsed = store._read(source, native, reader)
                    self.assertNotIn(PRIVATE, str(parsed), "native filtering failed")
                    self.assertEqual(parsed, expected, "reader lost or reordered public text")

                    receipt = store.capture(root, reader, request)["imported"]
                    self.assertEqual(receipt["count"], len(expected))
                    self.assertTrue(receipt["partial"])
                    turn = dict(request, provider=source, _importSource=source)
                    context = store.context(root, turn)
                    self.assertIn("早期问题🌙", context)
                    self.assertIn("最新答复", context)
                    self.assertNotIn("中段蓝鲸", context)
                    self.assertNotIn(PRIVATE, context)
                    self.assertEqual(
                        json.loads(file.read_bytes())["messages"],
                        expected,
                        "model budget or store filter truncated display text",
                    )
