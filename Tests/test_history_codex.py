"""Synthetic paginated Codex stores and traditional per-thread rollouts."""

import json
import sqlite3
import sys
import unittest
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from history_codex import read


def event(kind, **fields):
    return {"type": kind, "payload": fields}


def message(role, text, **fields):
    part = "input_text" if role == "user" else "output_text"
    return event(
        "response_item",
        type="message",
        role=role,
        content=[dict(type=part, text=text)],
        **fields,
    )


class HistoryCodexTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve() / "示例 #?"
        self.root.mkdir()
        self.native = str(uuid4())
        self.rollout = (
            self.root
            / "sessions/2001/01/02"
            / f"rollout-2001-01-02-{self.native}.jsonl"
        )
        self.rollout.parent.mkdir(parents=True)
        self.pages = self.root / "thread_history_10.sqlite"

    def index(self, path):
        with closing(sqlite3.connect(self.root / "state_5.sqlite")) as db:
            db.execute("CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT)")
            db.execute("INSERT INTO threads VALUES (?, ?)", (self.native, str(path)))
            db.commit()

    def write(self, *items):
        self.rollout.write_text("".join(json.dumps(x) + "\n" for x in items))

    def test_live_pages_are_ordered_and_filtered_and_replace_stale_jsonl(self):
        self.write(message("user", "stale"))
        (self.root / "thread_history_9.sqlite").write_bytes(b"old")
        with closing(sqlite3.connect(self.pages)) as db:
            db.executescript("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE thread_items(
                    thread_id TEXT, rollout_ordinal INTEGER, item_type TEXT, item_json TEXT,
                    PRIMARY KEY(thread_id, rollout_ordinal)
                );
            """)

            def add(n, kind, **fields):
                db.execute(
                    "INSERT INTO thread_items VALUES (?, ?, ?, ?)",
                    (self.native, n, kind, json.dumps(dict(type=kind, **fields))),
                )

            add(9, "agentMessage", phase="final_answer", text="答复")
            add(
                1,
                "userMessage",
                content=[
                    dict(type="image", text="hidden", url="data:image/png;base64,AAAA"),
                    dict(
                        type="text",
                        text="<environment_context>hidden</environment_context>",
                    ),
                    dict(type="text", text="第一段"),
                    dict(type="text", text="第二段"),
                    dict(type="localImage", path="hidden"),
                ],
            )
            add(2, "agentMessage", phase="analysis", text="hidden")
            add(3, "agentMessage", phase="commentary", text="处理进度")
            add(
                4,
                "userMessage",
                content=[dict(type="text", text="<task_context>hidden</task_context>")],
            )
            add(
                5,
                "userMessage",
                isMeta=True,
                content=[dict(type="text", text="hidden")],
            )
            add(6, "agentMessage", hidden=True, text="hidden")
            db.executemany(
                "INSERT INTO thread_items VALUES (?, 11, ?, 'not-json')",
                [(self.native, "reasoning"), (str(uuid4()), "userMessage")],
            )
            db.commit()
            self.assertEqual(
                read(self.root, self.native.upper()),
                [
                    dict(role="user", text="第一段\n第二段"),
                    dict(role="assistant", text="处理进度"),
                    dict(role="assistant", text="答复"),
                ],
            )

    def test_legacy_response_items_and_events_filter_and_preserve_repeats(self):
        self.index(self.rollout)
        self.write(
            event("session_meta", id=self.native),
            message("developer", "hidden"),
            message("system", "hidden"),
            message("user", "# AGENTS.md instructions for sample\nhidden"),
            message("user", "<environment_context>hidden</environment_context>"),
            message("user", "role=worker。示例前缀\n\n请求"),
            event("event_msg", type="user_message", message="请求", images=["hidden"]),
            message("assistant", "hidden", channel="analysis"),
            message("assistant", "hidden", recipient="tool"),
            event("response_item", type="reasoning", text="hidden"),
            event("event_msg", type="agent_reasoning", message="hidden"),
            event("response_item", type="function_call_output", output="hidden"),
            message("assistant", "结果", phase="final_answer"),
            event("event_msg", type="agent_message", message="结果"),
            event("event_msg", type="user_message", message="再来"),
            event("event_msg", type="user_message", message="再来"),
            event(
                "event_msg",
                type="agent_message",
                message="完成 data:image/png;base64,AAHH==",
            ),
        )
        with self.rollout.open("ab") as file:
            file.write(b'{"type":')
        self.assertEqual(
            read(self.root, self.native),
            [
                dict(role="user", text="请求"),
                dict(role="assistant", text="结果"),
                dict(role="user", text="再来"),
                dict(role="user", text="再来"),
                dict(role="assistant", text="完成"),
            ],
        )

    def test_pre_index_lookup_and_mismatched_thread(self):
        self.assertEqual(read(self.root, self.native), [])
        self.write(message("user", "测试"))
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="测试")])
        self.write(event("session_meta", id=str(uuid4())), message("user", "hidden"))
        self.assertEqual(read(self.root, self.native), [])

    def test_choice_replies_and_prefixed_user_text_survive_without_metadata(self):
        pairs = [
            {"question": "画布用什么颜色？", "answer": "浅蓝", "id": "hidden"},
            {"question": "还要加边框吗？", "answer": "不用", "id": "hidden"},
        ]
        opening = "<send_user_message_question_reply>"
        closing = "</send_user_message_question_reply>"
        context = (
            "# AGENTS.md instructions for sample\n\n<INSTRUCTIONS>hidden</INSTRUCTIONS>\n"
            "<environment_context><cwd>hidden</cwd></environment_context>\n"
        )
        self.write(
            message("user", context + "请画个示意图"),
            message("user", "<heartbeat>hidden</heartbeat>"),
            message("user", context + opening + json.dumps(pairs) + closing),
            message("user", opening + "not-json" + closing),
            message("user", "<image>"),
            message("user", "</image>"),
            message("user", "<div>保留代码</div>"),
            message(
                "assistant", "示例完成\n<oai-mem-citation>hidden</oai-mem-citation>"
            ),
        )
        self.assertEqual(
            read(self.root, self.native),
            [
                dict(role="user", text="请画个示意图"),
                dict(
                    role="user", text="画布用什么颜色？\n浅蓝\n\n还要加边框吗？\n不用"
                ),
                dict(role="user", text="<div>保留代码</div>"),
                dict(role="assistant", text="示例完成"),
            ],
        )

    def test_reject_invalid_id_and_linked_history_index(self):
        for value in [
            None,
            "",
            self.native.replace("-", ""),
            "{" + self.native + "}",
            "../" + self.native,
            self.native + "\n",
        ]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                read(self.root, value)
        other = self.root.parent / "external.sqlite"
        other.touch()
        self.pages.symlink_to(other)
        with self.assertRaises(ValueError):
            read(self.root, self.native)

    def test_index_path_outside_sessions_is_not_followed(self):
        outside = self.root.parent / self.rollout.name
        outside.write_text(json.dumps(message("user", "hidden")))
        self.index(outside)
        self.assertEqual(read(self.root, self.native), [])

    def test_symlinked_file_and_directory_cannot_escape(self):
        outside = self.root.parent / self.rollout.name
        outside.write_text(json.dumps(message("user", "hidden")))
        self.index(self.rollout)
        self.rollout.symlink_to(outside)
        self.assertEqual(read(self.root, self.native), [])
        self.rollout.unlink()
        self.rollout.parent.rmdir()
        self.rollout.parent.symlink_to(outside.parent)
        self.assertEqual(read(self.root, self.native), [])
