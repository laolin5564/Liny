"""Synthetic paginated Codex stores and traditional per-thread rollouts."""

import json
import os
import sqlite3
import sys
import unittest
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import history_store
from history_codex import MATERIAL, read, title, title_from_messages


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
                        source="environment_context",
                        text="<environment_context>hidden</environment_context>",
                    ),
                    dict(type="text", text="第一段"),
                    dict(type="text", text="第二段"),
                    dict(type="localImage", path="/sample/shot.png"),
                ],
            )
            add(2, "agentMessage", phase="analysis", text="hidden")
            add(3, "agentMessage", phase="commentary", text="处理进度")
            add(
                4,
                "userMessage",
                source="task_context",
                content=[dict(type="text", text="<task_context>hidden</task_context>")],
            )
            add(
                5,
                "userMessage",
                isMeta=True,
                content=[dict(type="text", text="hidden")],
            )
            add(6, "agentMessage", hidden=True, text="hidden")
            add(7, "developerMessage", text="developer instructions")
            add(8, "mcpToolCall", name="ask_user", arguments={})
            db.execute(
                "UPDATE thread_items SET item_type=NULL WHERE rollout_ordinal IN (1, 7, 8, 9)"
            )
            db.executemany(
                "INSERT INTO thread_items VALUES (?, 11, ?, 'not-json')",
                [(self.native, "reasoning"), (str(uuid4()), "userMessage")],
            )
            db.commit()
            result = read(self.root, self.native.upper())
            self.assertEqual(
                result,
                [
                    dict(
                        role="user",
                        text="第一段\n第二段",
                        attachments=[
                            dict(kind="image", media_type="image/png"),
                            dict(kind="image", name="shot.png", path="/sample/shot.png"),
                        ],
                    ),
                    dict(role="assistant", text="处理进度"),
                    dict(role="assistant", text="答复"),
                ],
            )
            self.assertNotIn("AAAA", json.dumps(result, ensure_ascii=False))

    def test_corrupt_typed_page_does_not_restore_stale_rollout(self):
        self.write(message("user", "old branch"))
        with closing(sqlite3.connect(self.pages)) as db:
            db.execute("CREATE TABLE thread_items(thread_id, rollout_ordinal, item_type, item_json)")
            self.assertEqual(read(self.root, self.native), [dict(role="user", text="old branch")])
            db.execute(
                "INSERT INTO thread_items VALUES (?, 1, 'userMessage', ?)",
                (self.native, '{"type":"userMess'),
            )
            db.commit()
            self.assertEqual(read(self.root, self.native), [])

    def test_bad_page_rows_do_not_abort_import_or_reassign_replies(self):
        def question(text):
            return json.dumps(
                dict(type="userMessage", content=[dict(type="text", text=text)])
            )

        def answer(text):
            return json.dumps(dict(type="agentMessage", text=text))

        self.write(message("user", "stale"))
        with closing(sqlite3.connect(self.pages)) as db:
            db.execute(
                "CREATE TABLE thread_items(thread_id, rollout_ordinal, item_type, item_json)"
            )
            rows = [
                (None, question("问题一")),
                ("agentMessage", '{"type":"agentMessage","text":"truncated'),
                ("agentMessage", answer("回答一")),
                ("userMessage", '{"type":"userMessage",'),
                (None, answer("回答二")),
                ("", question("问题三")),
                (None, answer("回答三")),
                ("agentMessage", None),
            ]
            db.executemany(
                "INSERT INTO thread_items VALUES (?, ?, ?, ?)",
                [(self.native, n, kind, raw) for n, (kind, raw) in enumerate(rows)],
            )
            db.commit()
        expected = [
            dict(role="user", text="问题一"),
            dict(role="assistant", text="回答一"),
            dict(role="user", text="〔原记录损坏，无法确认后续回复对应的问题〕"),
            dict(role="assistant", text="回答二"),
            dict(role="user", text="问题三"),
            dict(role="assistant", text="回答三"),
        ]
        self.assertEqual(read(self.root, self.native), expected)
        self.assertEqual(read(self.root, self.native), expected)

    def test_old_pages_without_type_column_skip_truncated_utf8(self):
        with closing(sqlite3.connect(self.pages)) as db:
            db.execute("CREATE TABLE thread_items(thread_id, rollout_ordinal, item_json)")
            db.execute(
                "INSERT INTO thread_items VALUES (?, 1, CAST(X'7BE4' AS TEXT))",
                (self.native,),
            )
            prompt = dict(type="userMessage", content=[dict(type="text", text="问题")])
            db.execute(
                "INSERT INTO thread_items VALUES (?, 2, ?)", (self.native, json.dumps(prompt))
            )
            db.commit()
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="问题")])

    def test_legacy_response_items_and_events_filter_by_source_and_preserve_repeats(self):
        self.index(self.rollout)
        self.write(
            event("session_meta", id=self.native),
            event("turn_context", cwd="/sample", developer_instructions="hidden"),
            message("developer", "hidden"),
            message("system", "hidden"),
            message("user", "# AGENTS.md instructions for sample\nhidden", source="instructions"),
            message("user", "<environment_context>hidden</environment_context>", isMeta=True),
            message("user", "内部任务简报", metadata={"source": "team_brief"}),
            message("user", "工具回执", tool_call_id="call_1"),
            message("user", "请求"),
            event(
                "event_msg",
                type="user_message",
                message="请求",
                local_images=["/sample/diagram.png"],
            ),
            message("assistant", "hidden", channel="analysis"),
            message("assistant", "hidden", recipient="tool"),
            event("response_item", type="reasoning", text="hidden"),
            event("event_msg", type="agent_reasoning", message="hidden"),
            event("response_item", type="function_call", name="shell", arguments="{}"),
            event("response_item", type="function_call_output", output="hidden"),
            event("event_msg", type="exec_command_begin", command="ls"),
            event("event_msg", type="exec_command_end", exit_code=0),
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
                dict(
                    role="user",
                    text="请求",
                    attachments=[
                        dict(kind="image", name="diagram.png", path="/sample/diagram.png")
                    ],
                ),
                dict(role="assistant", text="结果"),
                dict(role="user", text="再来"),
                dict(role="user", text="再来"),
                dict(role="assistant", text="完成"),
            ],
        )

    def test_material_liny_put_into_the_thread_is_not_imported_as_a_reply(self):
        handed_over = MATERIAL + '[{"source":"conversation_history","data":"首页用蓝底"}]'
        expected = [
            dict(role="user", text="继续"),
            dict(role="assistant", text="已按蓝底修改"),
        ]
        self.index(self.rollout)
        self.write(
            event("session_meta", id=self.native),
            message("assistant", handed_over),
            message("user", "继续"),
            message("assistant", "已按蓝底修改"),
        )
        self.assertEqual(read(self.root, self.native), expected)
        with closing(sqlite3.connect(self.pages)) as db:
            db.execute("CREATE TABLE thread_items(thread_id, rollout_ordinal, item_type, item_json)")
            rows = [
                dict(type="agentMessage", text=handed_over),
                dict(type="userMessage", content=[dict(type="text", text="继续")]),
                dict(type="agentMessage", text="已按蓝底修改"),
            ]
            db.executemany(
                "INSERT INTO thread_items VALUES (?, ?, ?, ?)",
                [(self.native, n, row["type"], json.dumps(row)) for n, row in enumerate(rows, 1)],
            )
            db.commit()
        self.assertEqual(read(self.root, self.native), expected)

    def test_pre_index_lookup_and_mismatched_thread(self):
        self.assertEqual(read(self.root, self.native), [])
        self.write(message("user", "测试"))
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="测试")])
        self.write(event("session_meta", id=str(uuid4())), message("user", "hidden"))
        self.assertEqual(read(self.root, self.native), [])

    def test_prefix_like_user_text_blank_lines_and_unsourced_legacy_records_are_not_trimmed(self):
        pairs = [
            {"question": "画布用什么颜色？", "answer": "浅蓝"},
            {"question": "还要加边框吗？", "answer": "不用"},
        ]
        reply_tag = (
            "<send_user_message_question_reply>"
            + json.dumps(pairs, ensure_ascii=False)
            + "</send_user_message_question_reply>"
        )
        legacy_unsourced = (
            "# AGENTS.md instructions for sample\n\n"
            "<INSTRUCTIONS>legacy</INSTRUCTIONS>\n"
            "<environment_context><cwd>/sample</cwd></environment_context>\n"
            "请画个示意图"
        )
        worker_question = "role=worker 是什么意思？\n\n  请结合示例说明\n"
        xml_discussion = "<environment_context>为什么会出现在旧记录里？</environment_context>"
        task_tag = "<task_context>用户自己的 XML 样例</task_context>"
        multiline_with_blanks = "\n第一段\n\n\n  第二段缩进\n\n第三段\n"

        self.write(
            # Sourced internal records are filtered by provenance, not text prefix.
            message("developer", "# AGENTS.md instructions\n真实开发者指令"),
            message("user", "<heartbeat>internal</heartbeat>", source="heartbeat"),
            message("user", "内部续跑", source="goal_continuation"),
            # Legacy unsourced record: do not guess or strip prefix.
            message("user", legacy_unsourced),
            # Legitimate user messages starting with legacy prefixes or XML tags.
            message("user", worker_question, source="user"),
            message("user", xml_discussion, source="user"),
            message("user", reply_tag, source="user"),
            message("user", task_tag),
            message("user", "<image>"),
            message("user", "</image>"),
            message("user", "<div>保留代码</div>"),
            message("user", multiline_with_blanks, source="user"),
            message(
                "assistant",
                "第一段答复\n\n第二段答复\n<oai-mem-citation>hidden</oai-mem-citation>",
            ),
        )
        before = self.rollout.read_bytes()
        self.assertEqual(
            read(self.root, self.native),
            [
                dict(role="user", text=legacy_unsourced),
                dict(role="user", text=worker_question),
                dict(role="user", text=xml_discussion),
                dict(role="user", text=reply_tag),
                dict(role="user", text=task_tag),
                dict(role="user", text="<image>"),
                dict(role="user", text="</image>"),
                dict(role="user", text="<div>保留代码</div>"),
                dict(role="user", text=multiline_with_blanks),
                dict(role="assistant", text="第一段答复\n\n第二段答复"),
            ],
        )
        self.assertEqual(self.rollout.read_bytes(), before)

    def test_mixed_old_and_new_rollout_attachments_replays_title_and_byte_immutability(self):
        self.index(self.rollout)
        legacy_text = "role=worker。旧版拼接前缀\n\n旧版未标来源的问题"
        new_prompt = "\n推送上线吧\n\n附上截图和文档"
        steer_prompt = "# AGENTS.md instructions 怎么精简？\n\n只看关键规则"
        self.write(
            event("session_meta", id=self.native),
            # Explicit internal developer instructions must not become messages or title.
            message("developer", "你是运行器助手，遵守工作区规则。"),
            event("response_item", type="mcp_tool_call", name="get_workflow", arguments={}),
            # Legacy record without source/turn_id: preserved verbatim without prefix guessing.
            message("user", legacy_text),
            message("assistant", "旧版答复"),
            # Modern turn with explicit turn_id, attachments, blank lines, and mirrors.
            event("event_msg", type="task_started", turn_id="turn-new-1"),
            event(
                "event_msg",
                type="user_message",
                message=new_prompt,
                item_id="u-1",
                local_images=["/work/deploy.png"],
                files=[{"path": "/work/notes.md", "name": "notes.md", "id": "att-1"}],
            ),
            event(
                "response_item",
                type="message",
                role="user",
                item_id="u-1",
                content=[
                    dict(type="input_text", text=new_prompt),
                    dict(type="input_image", image_url="data:image/png;base64,SECRETBASE64"),
                    dict(type="input_file", path="/work/notes.md", filename="notes.md", id="att-1"),
                ],
            ),
            # Pure-attachment user message (no text) must survive and deduplicate across mirror.
            event(
                "event_msg",
                type="user_message",
                message="",
                item_id="u-2",
                local_images=["/work/only.png"],
            ),
            event(
                "response_item",
                type="message",
                role="user",
                item_id="u-2",
                content=[dict(type="localImage", path="/work/only.png")],
            ),
            # Steering message with legacy prefix opening.
            event(
                "event_msg",
                type="user_message",
                message=steer_prompt,
                clientUserMessageId="steer-1",
            ),
            # Internal tool/system frames inside the turn are ignored.
            event(
                "response_item",
                type="message",
                role="user",
                source="context",
                content=[dict(type="input_text", text="内部资料片段")],
            ),
            event("event_msg", type="agent_message", message="已收到\n\n准备处理", item_id="a-1"),
            message("assistant", "已收到\n\n准备处理", item_id="a-1"),
            event("event_msg", type="task_complete", turn_id="turn-new-1"),
            # Full replay of completed turn (both with and without item_ids) + explicit replay flag.
            event("event_msg", type="task_started", turn_id="turn-new-1"),
            event("event_msg", type="user_message", message=new_prompt, local_images=["/work/deploy.png"], files=[{"path": "/work/notes.md", "name": "notes.md", "id": "att-1"}]),
            event("response_item", type="message", role="user", content=[dict(type="input_text", text=new_prompt), dict(type="localImage", path="/work/deploy.png"), dict(type="input_file", path="/work/notes.md", filename="notes.md", id="att-1")]),
            event("event_msg", type="user_message", message="", local_images=["/work/only.png"]),
            event("event_msg", type="user_message", message=steer_prompt),
            event("event_msg", type="agent_message", message="已收到\n\n准备处理"),
            event("event_msg", type="task_complete", turn_id="turn-new-1"),
            event("event_msg", type="user_message", message="重复标记帧", isReplay=True),
            # Rolled-back turn followed by a new legitimate turn.
            event("event_msg", type="task_started", turn_id="turn-rb"),
            event("event_msg", type="user_message", message="撤回的消息", item_id="u-rb"),
            event("event_msg", type="task_complete", turn_id="turn-rb"),
            event("event_msg", type="thread_rolled_back", num_turns=1),
            event("event_msg", type="task_started", turn_id="turn-rb"),
            event("event_msg", type="user_message", message="撤回后重发", item_id="u-rb"),
            event("event_msg", type="task_complete", turn_id="turn-rb"),
        )

        state_file = self.root / "state_5.sqlite"
        rollout_before = self.rollout.read_bytes()
        state_before = state_file.read_bytes()
        files_before = sorted(p.relative_to(self.root) for p in self.root.rglob("*"))

        parsed = read(self.root, self.native)
        self.assertEqual(
            parsed,
            [
                dict(role="user", text=legacy_text),
                dict(role="assistant", text="旧版答复"),
                dict(
                    role="user",
                    text=new_prompt,
                    attachments=[
                        dict(
                            kind="image",
                            name="deploy.png",
                            path="/work/deploy.png",
                            media_type="image/png",
                        ),
                        dict(kind="file", name="notes.md", path="/work/notes.md", id="att-1"),
                    ],
                ),
                dict(
                    role="user",
                    text="",
                    attachments=[
                        dict(kind="image", name="only.png", path="/work/only.png"),
                    ],
                ),
                dict(role="user", text=steer_prompt),
                dict(role="assistant", text="已收到\n\n准备处理"),
                dict(role="user", text="撤回后重发"),
            ],
        )
        self.assertNotIn("SECRETBASE64", json.dumps(parsed, ensure_ascii=False))
        # First real user entry is preserved verbatim as title source for legacy unsourced record.
        self.assertEqual(title(self.root, self.native), "role=worker。旧版拼接前缀")
        # Original files and directory layout remain byte-for-byte unchanged.
        self.assertEqual(self.rollout.read_bytes(), rollout_before)
        self.assertEqual(state_file.read_bytes(), state_before)
        self.assertEqual(
            sorted(p.relative_to(self.root) for p in self.root.rglob("*")),
            files_before,
        )

    def test_paginated_mixed_records_attachments_replays_title_and_byte_immutability(self):
        with closing(sqlite3.connect(self.pages)) as db:
            db.execute(
                """
                CREATE TABLE thread_items(
                    thread_id TEXT,
                    rollout_ordinal INTEGER,
                    turn_id TEXT,
                    item_type TEXT,
                    source TEXT,
                    item_json TEXT
                )
                """
            )
            rows = [
                # Internal developer/context/tool rows before real user message.
                (1, "t0", "developerMessage", "developer", dict(type="developerMessage", text="不要当标题")),
                (2, "t0", "userMessage", "instructions", dict(type="userMessage", content=[dict(type="text", text="内部指令")])),
                (3, "t0", "mcpToolCall", "tool", dict(type="mcpToolCall", name="get_context")),
                # First real user message with leading blank lines and attachments.
                (
                    4,
                    "t1",
                    "userMessage",
                    "user",
                    dict(
                        type="userMessage",
                        id="m-1",
                        content=[
                            dict(type="text", text="\n\n推送上线吧\n\n附带说明"),
                            dict(type="localImage", path="/work/preview.png"),
                            dict(type="reference", path="/work/docs/spec.md", name="spec.md"),
                        ],
                    ),
                ),
                # Duplicate item_id in same turn -> filtered as replay.
                (
                    5,
                    "t1",
                    "userMessage",
                    "user",
                    dict(
                        type="userMessage",
                        id="m-1",
                        content=[
                            dict(type="text", text="\n\n推送上线吧\n\n附带说明"),
                            dict(type="localImage", path="/work/preview.png"),
                            dict(type="reference", path="/work/docs/spec.md", name="spec.md"),
                        ],
                    ),
                ),
                (6, "t1", "agentMessage", "assistant", dict(type="agentMessage", id="a-1", text="第一轮答复")),
                # Second turn: pure attachment message + prefix-like legal user text, reusing id="m-1".
                (
                    7,
                    "t2",
                    "userMessage",
                    "user",
                    dict(
                        type="userMessage",
                        id="m-1",
                        content=[dict(type="localImage", path="/work/only-page.png")],
                    ),
                ),
                (
                    8,
                    "t2",
                    "userMessage",
                    None,
                    dict(
                        type="userMessage",
                        content=[dict(type="text", text="role=worker 在新架构下还需要吗？")],
                    ),
                ),
                # Full replay of t1 after t2 (with and without id).
                (
                    9,
                    "t1",
                    "userMessage",
                    "user",
                    dict(
                        type="userMessage",
                        content=[
                            dict(type="text", text="\n\n推送上线吧\n\n附带说明"),
                            dict(type="localImage", path="/work/preview.png"),
                            dict(type="reference", path="/work/docs/spec.md", name="spec.md"),
                        ],
                    ),
                ),
                (10, "t1", "agentMessage", "assistant", dict(type="agentMessage", text="第一轮答复")),
                # Unsourced legacy row in same database.
                (
                    11,
                    None,
                    None,
                    None,
                    dict(
                        type="userMessage",
                        content=[dict(type="text", text="<environment_context>legacy</environment_context>\n旧记录")],
                    ),
                ),
            ]
            db.executemany(
                "INSERT INTO thread_items VALUES (?, ?, ?, ?, ?, ?)",
                [
                    (self.native, ordinal, tid, kind, src, json.dumps(payload))
                    for ordinal, tid, kind, src, payload in rows
                ],
            )
            db.commit()

        before = self.pages.read_bytes()
        files_before = sorted(p.relative_to(self.root) for p in self.root.rglob("*"))

        parsed = read(self.root, self.native)
        self.assertEqual(
            parsed,
            [
                dict(
                    role="user",
                    text="\n\n推送上线吧\n\n附带说明",
                    attachments=[
                        dict(kind="image", name="preview.png", path="/work/preview.png"),
                        dict(kind="reference", name="spec.md", path="/work/docs/spec.md"),
                    ],
                ),
                dict(role="assistant", text="第一轮答复"),
                dict(
                    role="user",
                    text="",
                    attachments=[
                        dict(kind="image", name="only-page.png", path="/work/only-page.png"),
                    ],
                ),
                dict(role="user", text="role=worker 在新架构下还需要吗？"),
                dict(
                    role="user",
                    text="<environment_context>legacy</environment_context>\n旧记录",
                ),
            ],
        )
        # Title must come from the first real user message, skipping developer/internal rows and leading blank lines.
        self.assertEqual(title(self.root, self.native), "推送上线吧")
        self.assertEqual(self.pages.read_bytes(), before)
        self.assertEqual(
            sorted(p.relative_to(self.root) for p in self.root.rglob("*")),
            files_before,
        )

    def test_title_source_handles_attachment_only_and_internal_only_threads(self):
        # Thread with only developer/tool/assistant records yields no user title.
        self.write(
            event("session_meta", id=self.native),
            message("developer", "内部开发者指令"),
            message("user", "内部调度说明", source="orchestrator"),
            message("assistant", "助手自发回复"),
        )
        self.assertEqual(title(self.root, self.native), "")

        # Thread whose first real user turn has only an image attachment uses its attachment name.
        self.write(
            event("session_meta", id=self.native),
            message("developer", "内部开发者指令"),
            event(
                "response_item",
                type="message",
                role="user",
                content=[dict(type="localImage", path="/work/architecture.png")],
            ),
            message("user", "后续文本消息"),
        )
        self.assertEqual(title(self.root, self.native), "architecture.png")

        # Pure data-URI image without filename falls back cleanly.
        self.assertEqual(
            title_from_messages(
                [dict(role="user", text="", attachments=[dict(kind="image", media_type="image/png")])]
            ),
            "图片附件",
        )

    def test_event_msg_merges_local_images_and_data_uri_images_one_to_one(self):
        self.write(
            event(
                "event_msg",
                type="user_message",
                message="对比两张图",
                local_images=["/work/a.png", "/work/b.jpg"],
                images=[
                    "data:image/png;base64,AAAA",
                    "data:image/jpeg;base64,BBBB",
                ],
            )
        )
        result = read(self.root, self.native)
        self.assertEqual(
            result,
            [
                dict(
                    role="user",
                    text="对比两张图",
                    attachments=[
                        dict(kind="image", name="a.png", path="/work/a.png", media_type="image/png"),
                        dict(kind="image", name="b.jpg", path="/work/b.jpg", media_type="image/jpeg"),
                    ],
                )
            ],
        )
        self.assertNotIn("AAAA", json.dumps(result, ensure_ascii=False))
        self.assertNotIn("BBBB", json.dumps(result, ensure_ascii=False))

    def test_distinct_attachments_with_same_text_are_not_collapsed_as_mirrors(self):
        self.write(
            event("event_msg", type="task_started", turn_id="t1"),
            event("event_msg", type="user_message", message="看这张", local_images=["/work/a.png"]),
            event(
                "response_item",
                type="message",
                role="user",
                content=[
                    dict(type="input_text", text="看这张"),
                    dict(type="localImage", path="/work/b.png"),
                ],
            ),
            event("event_msg", type="task_complete", turn_id="t1"),
        )
        self.assertEqual(
            read(self.root, self.native),
            [
                dict(
                    role="user",
                    text="看这张",
                    attachments=[dict(kind="image", name="a.png", path="/work/a.png")],
                ),
                dict(
                    role="user",
                    text="看这张",
                    attachments=[dict(kind="image", name="b.png", path="/work/b.png")],
                ),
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

    def test_missing_indexed_rollout_recovers_only_one_matching_move(self):
        self.index(self.rollout)
        self.write(event("session_meta", id=self.native), message("user", "迁移前的记录"))
        moved = self.rollout.parent.parent / "03" / self.rollout.name
        moved.parent.mkdir()
        self.rollout.rename(moved)
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="迁移前的记录")])
        duplicate = moved.with_name(self.native + ".jsonl")
        duplicate.write_text(json.dumps(message("user", "other branch")))
        self.assertEqual(read(self.root, self.native), [])
        duplicate.unlink()
        self.write()  # An existing empty source wins over another copy.
        self.assertEqual(read(self.root, self.native), [])
        self.rollout.unlink()
        moved.write_text(json.dumps(event("session_meta", id=str(uuid4()))) + "\n" + json.dumps(message("user", "foreign")))
        self.assertEqual(read(self.root, self.native), [])

    def test_index_without_rollout_path_uses_only_one_regular_file(self):
        self.index("")
        self.write(message("user", "唯一正文"))
        alias = self.root / "sessions" / (self.native + ".jsonl")
        # Top-level entries are visited before the dated folder.
        alias.symlink_to(self.rollout)
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="唯一正文")])
        alias.unlink()
        alias.write_text(json.dumps(message("user", "另一分支")))
        self.assertEqual(read(self.root, self.native), [])

    def test_missing_indexed_rollout_counts_distinct_files_not_names(self):
        self.index(self.rollout)
        self.write(message("user", "唯一正文"))
        moved = self.rollout.parent.parent / "03" / self.rollout.name
        moved.parent.mkdir()
        self.rollout.rename(moved)
        alias = self.root / "sessions" / (self.native + ".jsonl")
        alias.hardlink_to(moved)
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="唯一正文")])
        alias.unlink()
        os.mkfifo(alias)
        self.assertEqual(read(self.root, self.native), [dict(role="user", text="唯一正文")])

    def test_invalid_or_redirected_index_does_not_search_for_a_substitute(self):
        self.index(self.rollout)
        other = self.rollout.with_name(self.native + ".jsonl")
        other.write_text(json.dumps(message("user", "别的副本")))
        self.rollout.symlink_to(self.root.parent / "missing")
        self.assertEqual(read(self.root, self.native), [])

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

    def test_legacy_markers_survive_capture_and_reopen_without_the_source(self):
        # Both streams describe one message. The context budget must not shorten
        # a snapshot that the desktop will use for search and position recovery.
        markers = {0: "卷首A17", 129: "卷中B38", 257: "卷尾C59"}
        expected = []
        frames = [event("session_meta", id=self.native)]
        for i in range(258):
            role = "assistant" if i % 2 else "user"
            text = f"第{i}条 " + "旧资料段" * 132 + markers.get(i, "")
            expected.append(dict(role=role, text=text))
            frames.append(message(role, text))
            kind = "agent_message" if i % 2 else "user_message"
            frames.append(event("event_msg", type=kind, message=text))
        self.write(*frames)
        with self.rollout.open("ab") as stream:
            stream.write(b'{"type":"response_item","payload":')

        root = self.root.parent / "library"
        project = self.root.parent / "project"
        project.mkdir()
        request = dict(
            source="codex", native=self.native, sid=uuid4().hex, project=str(project)
        )
        turn = dict(sid=request["sid"], project=str(project), _importSource="codex")
        with patch.dict(os.environ, CODEX_HOME=str(self.root)):
            receipt = history_store.capture(root, None, request)
            self.assertEqual(receipt["imported"]["count"], len(expected))
            self.assertTrue(receipt["imported"]["partial"])
            self.rollout.unlink()
            self.assertEqual(history_store.capture(root, None, request), receipt)

        saved = history_store.validate_binding(root, turn)["messages"]
        self.assertEqual(len(saved), len(expected))
        for index, row in enumerate(saved):
            self.assertEqual(row, expected[index], f"changed message {index}")
        for index, term in markers.items():
            hits = [i for i, row in enumerate(saved) if term in row["text"]]
            self.assertEqual(hits, [index], term)
            self.assertEqual(saved[index]["text"].count(term), 1)

    def test_interleaved_mirrors_respect_distinct_item_ids_within_one_task(self):
        expected = [dict(role="user", text="继续"), dict(role="assistant", text="收到")]
        for name, user, agent, count in (
            ("repeated steering", {"item_id": "q2"}, {"item_id": "a2"}, 2),
            ("matching ids", {"item_id": "q1"}, {"item_id": "a1"}, 1),
            ("legacy without mirror ids", {}, {}, 1),
        ):
            with self.subTest(name=name):
                self.write(
                    event("event_msg", type="task_started", turn_id="t1"),
                    message("user", "继续", item_id="q1"),
                    message("assistant", "收到", item_id="a1"),
                    event("event_msg", type="user_message", message="继续", **user),
                    event("event_msg", type="agent_message", message="收到", **agent),
                    event("event_msg", type="task_complete", turn_id="t1"),
                )
                self.assertEqual(read(self.root, self.native), expected * count)
