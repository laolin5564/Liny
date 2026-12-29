"""Offline, synthetic Claude Code stream-json fixtures and attachment tests."""

from __future__ import annotations

import base64
import json
import sys
import unittest
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import engine
import frames


def stream(kind, **fields):
    return {
        "type": "stream_event",
        "uuid": str(uuid.uuid4()),
        "parent_tool_use_id": None,
        "event": {"type": kind, **fields},
    }


def message_start(mid):
    return stream(
        "message_start",
        message={
            "type": "message",
            "id": mid,
            "model": "claude-fixture",
            "role": "assistant",
            "content": [],
        },
    )


def assistant(mid, *content):
    return {
        "type": "assistant",
        "uuid": str(uuid.uuid4()),
        "parent_tool_use_id": None,
        "message": {
            "type": "message",
            "id": mid,
            "role": "assistant",
            "content": list(content),
            "model": "claude-fixture",
        },
    }


def tool_output(tag, content, failed=False):
    body = {
        "type": "tool_result",
        "tool_use_id": tag,
        "content": content,
        "is_error": failed,
    }
    return {"type": "user", "message": {"role": "user", "content": [body]}}


def text(value):
    return {"type": "text", "text": value}


def delta(index, value):
    return stream(
        "content_block_delta", index=index, delta={"type": "text_delta", "text": value}
    )


def start(index, block):
    return stream("content_block_start", index=index, content_block=block)


def stop(index):
    return stream("content_block_stop", index=index)


def partial(index, data):
    return stream(
        "content_block_delta",
        index=index,
        delta={"type": "input_json_delta", "partial_json": data},
    )


class FrameTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory(prefix="MiniCode 帧 ")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.project = self.root / "本机工程"
        self.base = self.root / "快照"
        self.project.mkdir()
        self.base.mkdir()
        sid = uuid.uuid4()
        self.native = str(sid)
        self.turn = engine.new_turn(
            {
                "sid": sid.hex,
                "jid": uuid.uuid4().hex,
                "project": str(self.project),
                "prompt": "  检查这个文件  ",
            },
            self.root / "客户端",
        )

    def feed(self, *events, stage=None):
        for event in events:
            frames.reduce_frame(self.turn, event, stage)
            # A real app can exit at any frame, including inside tool input JSON.
            self.turn = json.loads(json.dumps(self.turn, ensure_ascii=False))

    def bodies(self):
        return [b["body"] for b in self.turn["blocks"] if b["kind"] == "text"]

    def test_poll_deltas_match_each_checkpoint_without_mutating_raw_frames(self):
        self.feed(message_start("m"), delta(0, "开头"))
        self.turn["blocks"].append(frames.block("s", "steer", "继续", state="pending"))
        batched = json.loads(json.dumps(self.turn))
        tool = {"type": "tool_use", "id": "cmd", "name": "Bash", "input": {}}
        polls = [
            ([delta(0, "一"), delta(0, "二"), delta(1, "其他"), delta(0, "三")], 3),
            ([delta(0, "四")], 1),
            ([
                delta(0, "五"), {"type": "steer_ack", "id": "s", "accepted": True},
                delta(0, "六"), start(2, tool), partial(2, '{"com'), partial(2, 'mand":"'),
            ], 5),
            ([
                partial(2, "echo "), partial(2, '📘"}'), stop(2),
                tool_output("cmd", "完成"), message_start("next"),
                delta(0, "新"), delta(0, "消息"),
            ], 5),
        ]
        for batch, count in polls:
            original = json.dumps(batch)
            self.feed(*batch)
            merged = list(frames.coalesce_deltas(batch))
            self.assertEqual(len(merged), count)
            self.assertEqual(json.dumps(batch), original)
            for frame in merged:
                frames.reduce_frame(batched, frame)
            batched = json.loads(json.dumps(batched))
            self.assertEqual(batched, self.turn)
        self.assertEqual(self.bodies(), ["开头一二三四五六", "其他", "新消息"])
        self.assertEqual(
            batched["blocks"][3], frames.block("cmd", "tool", "echo 📘", "Bash", "ok", "完成")
        )

    def test_sdk_deltas_completed_assistant_result_and_usage(self):
        self.feed(
            {
                "type": "system",
                "subtype": "init",
                "model": "default",
                "session_id": self.native,
                "cwd": "not-saved",
                "apiKeySource": "not-saved",
            },
            message_start("msg_1"),
            start(0, {"type": "thinking", "thinking": "", "signature": ""}),
            stream(
                "content_block_delta",
                index=0,
                delta={"type": "thinking_delta", "thinking": "not-saved"},
            ),
            stream(
                "content_block_delta",
                index=0,
                delta={"type": "signature_delta", "signature": "not-saved"},
            ),
            stop(0),
            assistant("msg_1", {"type": "redacted_thinking", "data": "not-saved"}),
            start(1, text("")),
            delta(1, "中文"),
        )
        self.assertEqual(self.bodies(), ["中文"])
        self.assertNotIn("not-saved", json.dumps(self.turn))
        self.feed(
            delta(1, "答案\n\n📘"),
            stop(1),
            assistant("msg_1", text("中文答案\n\n📘")),
            stream("message_delta", delta={"stop_reason": "end_turn"}),
            stream("message_stop"),
            {
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "session_id": self.native,
                "result": "中文答案\n\n📘",
                "duration_ms": 1200,
                "num_turns": 3,
                "usage": {
                    "input_tokens": 18,
                    "output_tokens": 31,
                    "cache_read_input_tokens": 690,
                    "cache_creation_input_tokens": 130,
                },
            },
        )
        frames.finish_blocks(self.turn, True)
        self.assertEqual(self.bodies(), ["中文答案\n\n📘"])
        self.assertEqual(self.turn["liveModel"], "claude-fixture")
        self.assertEqual(self.turn["native"], self.native)
        self.assertTrue(self.turn["_initialized"] and self.turn["_result"])
        fields = (
            "inputTokens",
            "outputTokens",
            "cachedTokens",
            "writeTokens",
            "duration",
            "steps",
        )
        self.assertEqual([self.turn[k] for k in fields], [18, 31, 690, 130, 1200, 3])

    def test_completed_blocks_with_shared_prefix_remain_distinct(self):
        self.feed(
            message_start("msg_1"),
            start(0, text("")),
            delta(0, "第一行"),
            stop(0),
            start(1, text("")),
            delta(1, "第一"),
            stop(1),
            assistant("msg_1", text("第一行"), text("第一")),
        )
        self.assertEqual(self.bodies(), ["第一行", "第一"])

    def test_assistant_without_partials_and_replayed_full_frame(self):
        first = assistant("msg_1", text("梳理接口"))
        second = assistant("msg_2", text("查看调用方"), text("执行测试"))
        self.feed(first, first, second, second)
        self.feed({"type": "result", "result": "梳理接口\n查看调用方\n执行测试"})
        self.assertEqual(self.bodies(), ["梳理接口", "查看调用方", "执行测试"])

    def test_split_assistant_frames_partial_final_and_distinct_message_ids(self):
        self.feed(
            message_start("msg_1"),
            start(0, text("")),
            delta(0, "检查"),
            assistant("msg_1", text("检查代码")),
            stop(0),
            start(1, text("")),
            delta(1, "修复"),
            stop(1),
            assistant("msg_1", text("修复")),
            message_start("msg_2"),
            start(0, text("")),
            delta(0, "检查代码"),
            stop(0),
            assistant("msg_2", text("检查代码")),
            {"type": "result", "result": "检查代码"},
        )
        self.assertEqual(self.bodies(), ["检查代码", "修复", "检查代码"])
        ids = [item["id"] for item in self.turn["blocks"]]
        self.assertEqual(len(ids), len(set(ids)))

    def test_chunked_tool_input_nested_output_and_replay(self):
        tool = {"type": "tool_use", "id": "toolu_1", "name": "Read", "input": {}}
        self.feed(
            message_start("msg_2"),
            start(1, tool),
            partial(1, '{"file_'),
            partial(1, 'path":"/session/workspace/代码 '),
            partial(1, '目录/输入.swift","offset":2}'),
            stop(1),
        )
        read = self.turn["blocks"][0]
        self.assertEqual(
            (read["name"], read["body"], read["state"]),
            ("Read", "代码 目录/输入.swift", "busy"),
        )
        full = assistant(
            "msg_2",
            {**tool, "input": {"file_path": "/session/workspace/代码 目录/输入.swift"}},
        )
        self.feed(
            full,
            tool_output(
                "toolu_1",
                [
                    text("一"),
                    {"type": "image", "source": {"data": "not-saved"}},
                    text("二"),
                ],
            ),
            full,
            {
                "type": "user",
                "message": {
                    "role": "user",
                    "content": [
                        text("not-saved"),
                        {"type": "image", "source": {"data": "not-saved"}},
                    ],
                },
            },
        )
        frames.finish_blocks(self.turn, True)
        self.assertEqual(len(self.turn["blocks"]), 1)
        read = self.turn["blocks"][0]
        self.assertEqual(
            (read["body"], read["detail"], read["state"]),
            ("代码 目录/输入.swift", "一\n二", "ok"),
        )
        self.assertNotIn("not-saved", json.dumps(self.turn))

    def test_tool_error_clipping_and_unfinished_tool_on_stop(self):
        self.feed(
            message_start("msg_3"),
            assistant(
                "msg_3",
                {
                    "type": "tool_use",
                    "id": "a",
                    "name": "Bash",
                    "input": {"command": "echo /workspace/path"},
                },
                {
                    "type": "tool_use",
                    "id": "b",
                    "name": "Write",
                    "input": {
                        "file_path": "/a/workspace/main.py",
                        "content": "not-saved",
                    },
                },
            ),
            tool_output("a", "失败\n" + ("错" * 5000), True),
            tool_output("b", "not-saved"),
            message_start("msg_4"),
            start(0, {"type": "tool_use", "id": "c", "name": "Edit", "input": {}}),
            partial(0, '{"new_string":"not-saved'),
        )
        frames.finish_blocks(self.turn, False)
        a, b, c = self.turn["blocks"]
        self.assertEqual(
            (a["name"], a["body"], a["state"]),
            ("Bash", "echo /workspace/path", "error"),
        )
        self.assertTrue(a["detail"].startswith("失败") and "折叠" in a["detail"])
        self.assertLess(len(a["detail"]), 4200)
        self.assertEqual((b["body"], b["detail"], b["state"]), ("main.py", "", "ok"))
        self.assertEqual(c["state"], "stopped")
        self.assertNotIn("not-saved", json.dumps(self.turn))

    def test_tool_malformed_partial_yields_to_authoritative_assistant(self):
        tool = {"type": "tool_use", "id": "tmp", "name": "Grep", "input": {}}
        self.feed(
            message_start("msg_1"),
            start(0, tool),
            partial(0, '{"pat'),
            stop(0),
            assistant(
                "msg_1", {**tool, "input": {"pattern": "search term", "path": "."}}
            ),
            tool_output("tmp", "found"),
        )
        self.assertEqual(len(self.turn["blocks"]), 1)
        b = self.turn["blocks"][0]
        self.assertEqual(
            (b["name"], b["body"], b["detail"]), ("Grep", "search term", "found")
        )

    def test_server_web_errors_do_not_become_success_on_finish_or_replay(self):
        for name in ("web_search", "web_fetch"):
            tool = {"type": "server_tool_use", "name": name, "id": name, "input": {}}
            error = {
                "type": name + "_tool_result",
                "tool_use_id": name,
                "content": {
                    "type": name + "_tool_result_error",
                    "error_code": "unavailable",
                    "debug": "not-saved",
                },
            }
            self.feed(start(0, tool), start(1, error), assistant("m", tool, error))
        frames.finish_blocks(self.turn, True)
        self.assertEqual(len(self.turn["blocks"]), 2)
        for item in self.turn["blocks"]:
            self.assertEqual(item["state"], "error")
            self.assertIn("unavailable", item["detail"])
        self.assertNotIn("not-saved", json.dumps(self.turn))

    def test_bash_command_is_complete_in_deltas_and_assistant_replay(self):
        command = "cd /session/workspace/项目\n" + ("echo 编译\n" * 200) + "exit 0"
        tool = {"type": "tool_use", "id": "cmd", "name": "Bash", "input": {}}
        payload = {"command": command, "description": "检查"}
        wire = json.dumps(payload, ensure_ascii=False)
        self.feed(
            message_start("m"),
            start(0, tool),
            partial(0, wire[:650]),
            partial(0, wire[650:]),
            stop(0),
        )
        self.assertEqual(self.turn["blocks"][0]["body"], command)
        self.feed(assistant("m", {**tool, "input": payload}))
        self.assertEqual(len(self.turn["blocks"]), 1)
        self.assertEqual(self.turn["blocks"][0]["body"], command)
        self.assertEqual(
            frames.tool_summary("Grep", {"pattern": "x" * 1200}),
            frames.clip("x" * 1200, 700),
        )

    def test_large_visible_output_preserves_whitespace_and_replays_once(self):
        tag = "../../source/unsafe"
        tool = {"type": "tool_use", "id": tag, "name": "Read", "input": {}}
        first = "  行首缩进\r\n" + ("文字📘" * 2000)
        last = "end-of-output\t\n"
        content = [
            text(first),
            {"type": "image", "source": {"data": "not-saved"}},
            {"type": "thinking", "thinking": "not-saved"},
            {"type": "redacted_thinking", "data": "not-saved"},
            text(last),
        ]
        full = assistant("m", tool)
        reply = tool_output(tag, content)
        self.feed(full, reply, stage=self.root)
        step = self.turn["blocks"][0]
        self.assertRegex(step["outputID"], r"^[0-9a-f]{32}$")
        folder = self.root / "ToolOutput"
        target = folder / (step["outputID"] + ".txt")
        self.assertEqual(target.read_bytes(), (first + "\n" + last).encode("utf-8"))
        self.assertEqual(step["detail"], frames.clip(first.strip()))
        self.assertNotIn("not-saved", json.dumps(self.turn))
        self.assertNotIn("end-of-output", json.dumps(self.turn))
        self.feed(full, stage=self.root)
        self.assertEqual(self.turn["blocks"], [step])
        self.feed(reply, full, stage=self.root)
        self.assertEqual(self.turn["blocks"], [step])
        self.assertEqual(list(folder.iterdir()), [target])
        self.feed(tool_output(tag, "较短的修正"), stage=self.root)
        self.assertNotIn("outputID", self.turn["blocks"][0])
        self.assertEqual(self.turn["blocks"][0]["detail"], "较短的修正")

    def test_only_long_displayable_tool_output_is_saved(self):
        self.feed(
            assistant(
                "m",
                {"type": "tool_use", "id": "a", "name": "Grep", "input": {}},
                {"type": "tool_use", "id": "b", "name": "Write", "input": {}},
                {"type": "thinking", "thinking": "not-saved" * 5000},
            ),
            tool_output("a", "字" * 4096),
            tool_output("b", "not-saved" * 5000),
            tool_output("missing", "not-saved" * 5000, failed=True),
            stage=self.root,
        )
        folder = self.root / "ToolOutput"
        self.assertFalse(folder.exists())
        self.assertEqual(self.turn["blocks"][0]["detail"], "字" * 4096)
        self.assertNotIn("outputID", json.dumps(self.turn))
        self.assertNotIn("not-saved", json.dumps(self.turn))
        failed = tool_output("b", "错" * 4097, failed=True)
        self.feed(start(1, failed["message"]["content"][0]), stage=self.root)
        step = self.turn["blocks"][1]
        self.assertEqual(step["state"], "error")
        self.assertIn("折叠", step["detail"])
        target = folder / (step["outputID"] + ".txt")
        self.assertEqual(target.read_text(encoding="utf-8"), "错" * 4097)
        self.feed(tool_output("b", "not-saved"), stage=self.root)
        corrected = self.turn["blocks"][1]
        self.assertEqual((corrected["state"], corrected["detail"]), ("ok", ""))
        self.assertNotIn("outputID", corrected)

    def test_output_write_failure_leaves_no_partial_or_dangling_reference(self):
        tool = {"type": "tool_use", "id": "t", "name": "Bash", "input": {}}
        event = tool_output("t", ("x" * 6000) + "tail")
        with patch.object(Path, "replace", side_effect=OSError("disk full")):
            self.feed(assistant("m", tool), event, stage=self.root)
        step = self.turn["blocks"][0]
        self.assertEqual(step["state"], "ok")
        self.assertNotIn("outputID", step)
        self.assertTrue(step["detail"].startswith("x" * 4096))
        self.assertIn("未保存", step["detail"])
        self.assertNotIn("tail", step["detail"])
        self.assertEqual(list((self.root / "ToolOutput").iterdir()), [])
        self.feed(event, stage=self.root)
        self.assertIn("outputID", self.turn["blocks"][0])

    def test_summary_helpers_and_limits(self):
        self.assertEqual(
            frames.tool_summary(
                "TodoWrite", {"todos": [{"content": "一"}, {"content": "二"}]}
            ),
            "一 · 二",
        )
        self.assertEqual(frames.tool_summary("Unknown", None), "")
        self.feed({"type": "system", "subtype": "compact_boundary"})
        self.assertEqual(self.turn["blocks"][0]["kind"], "note")
        self.feed(
            {"type": "result", "result": "仅有最终答复", "session_id": self.native}
        )
        self.assertEqual(self.bodies(), ["仅有最终答复"])
        self.assertTrue(self.turn["_initialized"])
        self.assertIn("登录", frames.reason("no_login"))
        self.assertIn(
            "新对话",
            frames.reason("cli_error", "No conversation found with session ID"),
        )
        self.assertIn("未知", frames.reason("未知"))

    def test_error_result_does_not_count_as_a_normal_answer(self):
        self.feed(
            {
                "type": "result",
                "subtype": "error_during_execution",
                "is_error": True,
                "session_id": self.native,
                "errors": ["first", "second"],
            }
        )
        self.assertEqual(self.bodies(), [])
        self.assertIn("first", self.turn["_remoteError"])
        self.assertIn("second", self.turn["_remoteError"])
        self.assertFalse(self.turn["_initialized"])

    def test_failed_subtype_without_flag_does_not_enable_resume(self):
        self.feed({
            "type": "result", "subtype": "error_during_execution",
            "session_id": self.native, "errors": "启动失败", "usage": "unavailable",
        })
        self.assertEqual(self.turn["_remoteError"], "启动失败")
        self.assertFalse(self.turn["_initialized"])
        self.assertEqual(self.bodies(), [])

    def test_assistant_error_without_content_and_unavailable_counters(self):
        self.feed({"type": "assistant", "error": "model_unavailable", "message": {}})
        self.assertEqual(self.turn["_remoteError"], "model_unavailable")

    def test_bad_optional_counters_do_not_lose_an_answer(self):
        self.feed({
            "type": "result", "result": "已完成", "session_id": self.native,
            "duration_ms": -1, "num_turns": "2",
            "usage": {"input_tokens": "unknown", "output_tokens": 8,
                      "cache_read_input_tokens": {}, "cache_creation_input_tokens": 2**64},
        })
        self.assertEqual(self.bodies(), ["已完成"])
        self.assertEqual((self.turn["duration"], self.turn["steps"]), (0, 2))
        self.assertEqual((self.turn["inputTokens"], self.turn["outputTokens"]), (0, 8))
        self.assertEqual((self.turn["cachedTokens"], self.turn["writeTokens"]), (0, 0))

    def attachment(self, kind, path):
        return {
            "id": uuid.uuid4().hex,
            "kind": kind,
            "path": str(path),
            "name": path.name,
        }

    def test_attachment_serialization_images_project_reference_and_external_utf8(self):
        png = self.root / "截屏.jpg"
        jpeg = self.root / "相机.png"
        # The Swift editor validates and transcodes actual pixels. Here the
        # transport must use the byte signatures, even for mismatched names.
        png.write_bytes(b"\x89PNG\r\n\x1a\nfixture")
        jpeg.write_bytes(b"\xff\xd8\xff\xe0fixture")
        external = self.root / "说明.md"
        external.write_bytes("带 BOM 的说明\n".encode("utf-8-sig"))
        src = self.project / "src" / "文件.swift"
        for tree in (self.project, self.base):
            (tree / "src").mkdir()
            (tree / "src" / src.name).write_text("not-inline")
        self.turn["attachments"] = [
            self.attachment("reference", src),
            self.attachment("image", png),
            self.attachment("file", external),
            self.attachment("image", jpeg),
        ]
        message = frames.user_frame({**self.turn, "_base": self.base})
        self.assertEqual(
            (message["type"], message["message"]["role"]), ("user", "user")
        )
        first, second, refs, prompt = message["message"]["content"]
        for part, mime, data in [
            (first, "image/png", png),
            (second, "image/jpeg", jpeg),
        ]:
            self.assertEqual(part["type"], "image")
            self.assertEqual(part["source"]["type"], "base64")
            self.assertEqual(part["source"]["media_type"], mime)
            self.assertEqual(
                base64.b64decode(part["source"]["data"], validate=True),
                data.read_bytes(),
            )
        self.assertIn("src/文件.swift", refs["text"])
        self.assertIn("带 BOM 的说明", refs["text"])
        self.assertNotIn("\ufeff", refs["text"])
        self.assertNotIn("not-inline", refs["text"])
        self.assertNotIn(str(self.root), refs["text"])
        self.assertEqual(prompt, text("  检查这个文件  "))
        self.turn["prompt"] = ""
        self.turn["attachments"] = [self.attachment("image", png)]
        self.assertEqual([part["type"] for part in frames.user_frame(self.turn)["message"]["content"]], ["image"])

    def test_invalid_or_excluded_attachments_fail_before_upload(self):
        for kind, file, data in (
            ("file", "nul.bin", b"zero\0byte"),
            ("file", "bad.bin", b"\xff\xfe"),
            ("image", "fake.png", b"not an image"),
            ("reference", "outside", b"not in project"),
            ("unknown", "unknown", b"bad kind"),
        ):
            item = self.root / file
            item.write_bytes(data)
            self.turn["attachments"] = [self.attachment(kind, item)]
            with self.subTest(file=file), self.assertRaises(ValueError):
                frames.user_frame({**self.turn, "_base": self.base})
        ignored = self.project / "ignored.txt"
        ignored.write_text("not in snapshot")
        self.turn["attachments"] = [self.attachment("reference", ignored)]
        with self.assertRaises(ValueError):
            frames.user_frame({**self.turn, "_base": self.base})

    def test_diagnostics_are_clean_before_every_checkpoint_and_public_event(self):
        secret = "SYNTHETIC_A020_012345"
        raw = "Authentication failed. Authorization: Bearer " + secret
        events = (
            dict(type="result", subtype="error_during_execution", errors=[raw]),
            dict(type="result", is_error=True, result="Bearer " + secret),
            dict(type="result", is_error=True, errors={"Authorization": "Basic " + secret}),
            dict(type="result", is_error=True, errors=['{"x-api-key": "' + secret + '"}']),
            dict(type="assistant", error=raw, message={}),
            dict(type="assistant", error="model_auth_error", message={"content": [text(raw)]}),
            dict(type="user", error={"message": raw}, message={}),
            dict(type="result", is_error=True, result=f"https://u:{secret}@example.invalid"),
            # Truncating to 1600 before redaction would leave the start of this value.
            dict(type="result", is_error=True, result="x" * 1588 + " Bearer " + secret),
        )
        public = []
        app = engine.Engine(
            self.root / "客户端", object(),
            lambda event: public.append(json.dumps(event, ensure_ascii=False)),
        )
        stage = app.stage(self.turn)
        stage.mkdir()
        for index, event in enumerate(events):
            with self.subTest(index=index):
                turn = json.loads(json.dumps(self.turn))
                original = json.dumps(event)
                frames.reduce_frame(turn, event, stage)
                self.assertEqual(json.dumps(event), original)
                app.update(turn, "run")
                self.assertNotIn(secret[:4], (stage / "turn.json").read_text())
                error = frames.reason("model_auth_error", turn["_remoteError"])
                app.update(turn, "error", error=error)
                self.assertIn("登录", error)
                self.assertNotIn(secret[:4], (stage / "turn.json").read_text())
                self.assertNotIn(secret[:4], "".join(public))
                self.assertIn("登录", public[-1])
        self.assertNotIn(secret, frames.reason("model_auth_error", raw))
        self.feed(dict(type="result", result=raw))
        self.assertEqual(self.bodies(), [raw])

    def test_failed_tool_and_consult_diagnostics_are_clean(self):
        secret = "SYNTHETIC_A020_012345"
        raw = "错" * 5000 + "\nAuthorization: Bearer " + secret
        self.feed(
            assistant("m", {"type": "tool_use", "id": "cmd", "name": "Bash", "input": {}}),
            tool_output("cmd", raw, failed=True),
            stage=self.root,
        )
        key = self.turn["blocks"][0]["outputID"]
        data = (self.root / "ToolOutput" / (key + ".txt")).read_text()
        self.assertTrue(data.startswith("错" * 5000))
        self.assertNotIn(secret, data)
        self.turn["provider"] = "deepseek"
        self.feed(dict(type="consult", id="q", question="示例", state="error", answer=raw))
        self.assertNotIn(secret, json.dumps(self.turn))


if __name__ == "__main__":
    unittest.main()
