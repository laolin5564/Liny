"""Offline official API fixtures. No user credentials, data, service or CLI calls."""

import hashlib
import http.client
import io
import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import deepseek as ds
import frames
import localrun
import quota


class Response(io.BytesIO):
    def __init__(self, data, status=200, retry_after=None):
        super().__init__(data if isinstance(data, bytes) else json.dumps(data).encode())
        self.status = status
        self.retry_after = retry_after

    def getheader(self, name):
        return self.retry_after if name == "Retry-After" else None


def tool(index, name, **args):
    return dict(
        index=index, id=f"c{index}", type="function",
        function=dict(name=name, arguments=json.dumps(args)),
    )


def tools_response(*calls):
    return sse(dict(tool_calls=calls, finish="tool_calls"))


def sse(*chunks, end=True):
    lines = [b": keep-alive\n\n"]
    for chunk in chunks:
        if isinstance(chunk, str):
            chunk = {"content": chunk}
        if "usage" in chunk:
            event = {"choices": [], **chunk}
        else:
            reason = chunk.pop("finish", None)
            event = {"choices": [{"index": 0, "delta": chunk, "finish_reason": reason}]}
        lines.append(b"data: " + json.dumps(event).encode() + b"\n\n")
    if end:
        lines.append(b"data: [DONE]\n\n")
    return Response(b"".join(lines))


class DeepSeekTests(unittest.TestCase):
    def setUp(self):
        self.key = "fixture-" + uuid.uuid4().hex
        self.client = self.enterContext(patch.object(http.client, "HTTPSConnection"))
        self.conn = self.client.return_value
        self.responses = []
        self.conn.getresponse.side_effect = lambda: self.responses.pop(0)
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.workspace = (
            self.root / "LocalSessions" / "deepseek" / uuid.uuid4().hex / "workspace"
        )
        self.workspace.mkdir(parents=True)
        self.opts = dict(model="", mode="ask", effort="", native="")
        self.outputs = []

    def ask(self, text="介绍当前项目", on_frame=None, cancelled=lambda: False, **kwargs):
        self.stage = self.root / "Runs" / uuid.uuid4().hex
        self.stage.mkdir(parents=True)
        msg = {"message": {"content": [{"type": "text", "text": text}]}}

        def emit(frame):
            self.outputs.append(frame)
            if on_frame:
                on_frame(frame)

        ds.run(
            self.workspace,
            self.stage,
            msg,
            {**self.opts, **kwargs},
            emit,
            cancelled,
            self.key,
        )
        return self.outputs[-1]

    def steer(self, mid, text, image=False):
        work = self.stage / ".local"
        if not work.exists():
            work.mkdir()
            (work / "steer-open").touch()
            localrun._save(
                self.stage / ".local.json", {"state": "running", "provider": "deepseek"}
            )
        parts = [{"type": "text", "text": text}]
        if image:
            parts.append(
                dict(type="image", source=dict(media_type="image/png", data="ZmFrZQ=="))
            )
        with patch.object(localrun, "_alive", return_value=True):
            return localrun.LocalRunner(self.root).steer(
                self.stage.name, mid, {"message": {"role": "user", "content": parts}}
            )

    def receipts(self):
        return [frame for frame in self.outputs if frame["type"] == "steer_ack"]

    def body(self, i=0):
        method, url, data, headers = self.conn.request.call_args_list[i].args
        self.assertEqual((method, url), ("POST", "/chat/completions"))
        self.assertEqual(headers["Authorization"], "Bearer " + self.key)
        self.assertNotIn(self.key.encode(), data)
        return json.loads(data)

    def rendered(self):
        turn = {"provider": "deepseek", "blocks": [], "_mid": "m0", "_seq": 0, "native": ""}
        for frame in self.outputs:
            frames.reduce_frame(turn, frame, self.stage)
        return turn["blocks"]

    def test_structured_messages_do_not_merge_instructions_with_user(self):
        text = "  推送上线吧\n\n保留空行  "
        req = dict(version=1, user=dict(text=text, attachments=[]),
                   runtime=dict(instructions="仅处理测试", role="host"), context=[],
                   capabilities=dict(internal_tools=True, tools=True))
        self.responses.append(sse("完成", {"finish": "stop"}))
        self.ask(text, request=req, control_identity=dict(project_id="p", session_id="s", task_id="t",
                                                         attempt_id="a", role="host"))
        body = self.body()
        self.assertEqual(body["messages"], [dict(role="system", content="仅处理测试"), dict(role="user", content=text)])
        self.assertIn("ask_user", [t["function"]["name"] for t in body["tools"]])

    def test_retry_one_request_discards_partial_stream_without_replaying_edits(self):
        write = tool(0, "write_file", path="sample", content="只执行一次")
        stale = tool(1, "write_file", path="stale", content="不能写入")
        self.responses.extend([
            sse(dict(reasoning_content="hidden-first", tool_calls=[write], finish="tool_calls")),
            Response({"error": self.key}, 503, "7"),
            sse("失效的开头", dict(reasoning_content="hidden-second", tool_calls=[stale]), end=False),
            sse("完整的回复", {"finish": "stop"}),
        ])
        with patch.object(ds, "_wait") as wait:
            result = self.ask(mode="edit")
        self.assertEqual(wait.call_count, 2)
        self.assertEqual(wait.call_args_list[0].args[0], 7)
        self.assertEqual(result["num_turns"], 2)
        self.assertEqual(self.conn.request.call_count, 4)
        self.assertEqual(self.body(1), self.body(2))
        self.assertEqual(self.body(2), self.body(3))
        self.assertEqual((self.workspace / "sample").read_text(), "只执行一次")
        self.assertFalse((self.workspace / "stale").exists())
        blocks = self.rendered()
        self.assertEqual(sum(b["name"] == "Write" for b in blocks), 1)
        self.assertEqual([b["body"] for b in blocks if b["kind"] == "text"], ["完整的回复"])
        history = next(self.workspace.parent.glob("*.json")).read_text()
        self.assertNotIn("失效的开头", history)
        for marker in ("hidden-first", "hidden-second", self.key):
            self.assertNotIn(marker, str(self.outputs) + history)

    def test_retry_date_delay_network_and_permanent_failures(self):
        with patch.object(ds.time, "time", return_value=0):
            self.assertEqual(ds._retry_delay("Thu, 01 Jan 1970 00:01:00 GMT", 0), 60)
        with patch.object(ds.random, "uniform", return_value=1):
            self.assertEqual(ds._retry_delay("bad header", 2), 4)
        self.conn.request.side_effect = [OSError(self.key), None]
        self.responses.append(sse("已恢复", {"finish": "stop"}))
        with patch.object(ds, "_wait") as wait:
            self.ask()
            wait.assert_called_once()
        self.conn.request.side_effect = None
        for status in (400, 401, 402, 403, 422):
            self.responses.append(Response({"error": self.key}, status))
            with self.assertRaises(ds.APIError) as failure:
                self.ask()
            self.assertEqual(failure.exception.status, status)
            self.assertNotIn(self.key, str(failure.exception))
        self.assertEqual(self.conn.request.call_count, 7)
        self.assertNotIn(self.key, str(self.outputs))

    def test_exhausted_retries_are_distinguishable_from_fatal_errors(self):
        self.responses.extend(Response({}, 429, "0") for _ in range(ds._RETRIES + 1))
        with self.assertRaisesRegex(ds.RequestInterrupted, "自动重试"):
            self.ask()
        self.assertEqual(self.conn.request.call_count, ds._RETRIES + 1)
        self.assertFalse(list(self.workspace.parent.glob("*.json")))
        self.assertFalse(any(f["type"] == "result" for f in self.outputs))

    def test_stop_and_steering_interrupt_retry_after(self):
        stop = threading.Event()
        self.responses.extend([
            Response({}, 503, "90"), Response({}, 429, "90"), sse("听到了", {"finish": "stop"})
        ])
        with patch.object(ds.time, "sleep", side_effect=AssertionError("unexpected sleep")):
            with self.assertRaisesRegex(ds.PublicError, "停止"):
                self.ask(
                    cancelled=stop.is_set,
                    on_frame=lambda frame: frame.get("subtype") == "deepseek_retry" and stop.set(),
                )
            self.assertEqual(self.conn.request.call_count, 1)
            mid = uuid.uuid4().hex
            self.ask(
                on_frame=lambda frame: frame.get("subtype") == "deepseek_retry"
                and self.steer(mid, "改为先列目录"),
            )
        self.assertEqual(self.conn.request.call_count, 3)
        self.assertEqual(self.body(2)["messages"][-1]["content"], "改为先列目录")
        self.assertEqual(self.receipts(), [dict(type="steer_ack", id=mid, accepted=True)])

    def test_large_result_is_addressable_in_prompt_and_ui_without_a_second_copy(self):
        marker = "中间的独有错误"
        prefix = "开头" + "甲" * 110000
        data = prefix + marker + "乙" * 120000 + "结尾"
        key = hashlib.sha256(data.encode()).hexdigest()[:32]
        (self.workspace / "日志").write_text(data)
        self.responses.extend([
            tools_response(tool(0, "read_file", path="日志")),
            tools_response(
                tool(0, "search_tool_output", output_id=key, query=marker),
                tool(1, "read_tool_output", output_id=key,
                     start_char=len(prefix) + 1, end_char=len(prefix) + len(marker)),
            ),
            sse("已找到", {"finish": "stop"}),
        ])
        self.ask()
        self.assertNotIn("read_tool_output", str(self.body()["tools"]))
        preview = self.body(1)["messages"][-1]["content"]
        self.assertTrue(preview.startswith("开头") and preview.endswith("结尾"))
        self.assertIn(key, preview)
        self.assertNotIn(marker, preview)
        self.assertLessEqual(len(preview), 16384)
        self.assertIn("search_tool_output", str(self.body(1)["tools"]))
        returned = self.body(2)["messages"][-2:]
        self.assertIn(marker, returned[0]["content"])
        self.assertEqual(returned[1]["content"], marker)
        block = next(b for b in self.rendered() if b["kind"] == "tool")
        self.assertEqual(block["outputID"], key)
        self.assertIn("结尾", block["detail"])
        self.assertEqual((self.stage / "ToolOutput" / (key + ".txt")).read_text(), data)
        self.assertFalse((self.workspace / "ToolOutput").exists())
        self.assertTrue(all(len(str(frame)) < 4096 for frame in self.outputs))

    def test_cumulative_medium_results_keep_handles_and_original_pairs(self):
        for i in range(6):
            (self.workspace / str(i)).write_text(f"第{i}份" + "中" * 1100)
        calls = [tool(i, "read_file", path=str(i)) for i in range(6)]
        self.responses.extend([tools_response(*calls), sse("完成", {"finish": "stop"})])
        with patch.object(ds.providers, "context_chars", return_value=12288):
            self.ask()
        results = self.body(1)["messages"][-len(calls):]
        self.assertEqual([row["tool_call_id"] for row in results], [c["id"] for c in calls])
        self.assertLessEqual(sum(len(row["content"]) for row in results), 4096)
        self.assertIn("output_id=", results[0]["content"])
        self.assertEqual(results[-1]["content"], (self.workspace / "5").read_text())

    def test_read_batches_overlap_preserve_order_and_fence_writes_and_mcp(self):
        for name in ("甲", "乙"):
            (self.workspace / name).write_text("旧" + name)
        calls = [
            tool(1, "read_file", path="乙"), tool(0, "read_file", path="甲"),
            tool(2, "write_file", path="甲", content="新甲"),
            tool(3, "fixture_mcp"), tool(4, "read_file", path="甲"),
        ]
        self.responses.extend([tools_response(*calls), sse("完成", {"finish": "stop"})])
        meet = threading.Barrier(2, timeout=3)
        second_finished = threading.Event()
        seen = []
        original = ds.Tools.call

        def observe(tools, name, args):
            if name == "read_file" and "write_file" not in seen:
                meet.wait()
                if args["path"] == "甲":
                    self.assertTrue(second_finished.wait(3))
                seen.append(args["path"])
                if args["path"] == "乙":
                    second_finished.set()
            else:
                seen.append(name)
                if name == "fixture_mcp":
                    return "扩展已完成"
            return original(tools, name, args)

        with patch.object(ds.Tools, "call", observe):
            self.ask(mode="edit")
        self.assertEqual(seen, ["乙", "甲", "write_file", "fixture_mcp", "read_file"])
        results = self.body(1)["messages"][-5:]
        self.assertEqual([m["tool_call_id"] for m in results], [f"c{i}" for i in range(5)])
        self.assertEqual([r["content"] for r in results], [
            "旧甲", "旧乙", "已写入 甲。", "扩展已完成", "新甲",
        ])
        tags = [
            f["message"]["content"][0]["tool_use_id"]
            for f in self.outputs if f["type"] == "user"
        ]
        self.assertEqual(tags, [f"deepseek-1-c{i}" for i in range(5)])

    def test_steering_after_concurrent_reads_skips_later_write(self):
        self.responses.extend([
            tools_response(
                tool(0, "list_directory"), tool(1, "list_directory"),
                tool(2, "write_file", path="stale", content="不能写入"),
            ),
            sse("已取消修改", {"finish": "stop"}),
        ])
        mid = uuid.uuid4().hex

        def steer(frame):
            if frame["type"] == "user" and frame["message"]["content"][0]["tool_use_id"].endswith("c0"):
                self.assertTrue(self.steer(mid, "不要修改"))

        self.ask(mode="edit", on_frame=steer)
        first, second, write, user = self.body(1)["messages"][-4:]
        self.assertEqual(first["content"], "空目录。")
        self.assertEqual(second["content"], first["content"])
        self.assertIn("未执行", write["content"])
        self.assertEqual(user["content"], "不要修改")
        self.assertFalse((self.workspace / "stale").exists())
        self.assertEqual(self.receipts(), [dict(type="steer_ack", id=mid, accepted=True)])

    def test_older_history_is_bounded_and_images_are_loaded_for_one_request(self):
        prior = self.workspace.parent / (uuid.uuid4().hex + ".json")
        image = {"type": "image_url", "image_url": {"url": "data:image/png;base64,ZmFrZQ=="}}
        row = {
            "previous": "",
            "user": {"role": "user", "content": [
                {"type": "text", "text": "旧资料" * 40000}, image,
                {"type": "text", "text": "旧图例"},
            ]},
            "followups": [{"role": "user", "content": "更正，改为蓝色，保留文字。"}],
            "answer": "已完成边框，下一步修改图标。",
            "reasoning_content": "not-visible",
        }
        prior.write_text(json.dumps(row, ensure_ascii=False))
        self.responses.extend([
            tools_response(tool(0, "list_history_images")),
            tools_response(tool(0, "load_history_image", image_id="img-1")),
            tools_response(tool(0, "list_directory")),
            sse("已看图", {"finish": "stop"}),
        ])
        with patch.object(ds.providers, "context_chars", return_value=8192) as budget:
            self.ask("继续调整", native=prior.stem, model="deepseek-fixture")
            budget.assert_called_once_with("deepseek", "deepseek-fixture")
        history, latest = self.body(0)["messages"]
        self.assertLessEqual(len(history["content"]), 4096)
        self.assertIn("改为蓝色", history["content"])
        self.assertIn("下一步修改图标", history["content"])
        self.assertEqual(latest["content"], "继续调整")
        self.assertIn("load_history_image", str(self.body(0)["tools"]))
        self.assertIn("img-1", str(self.body(1)["messages"][-1]))
        self.assertEqual(self.body(2)["messages"][-1]["content"][-1], image)
        for index in (0, 1, 3):
            self.assertNotIn("base64,", str(self.body(index)))
        self.assertNotIn("not-visible", str(self.body(0)))
        self.assertEqual(json.loads(prior.read_text()), row)
        self.assertNotIn("base64,", (prior.parent / (self.stage.name + ".json")).read_text())

    def test_catalog_does_not_publish_a_reflected_key(self):
        self.responses.append(Response({"data": [
            {"id": "deepseek-flash", "name": "demo-" + self.key},
            {"id": "deepseek-" + self.key, "name": "demo"},
        ]}))
        result = ds.probe(self.key)
        self.assertNotIn(self.key, json.dumps(result))
        self.assertEqual([model["title"] for model in result["models"]], ["deepseek-flash"])

    def test_catalog_prefers_flash_and_reads_per_model_efforts(self):
        self.responses.append(
            Response(
                {
                    "data": [
                        {
                            "id": "deepseek-v4-pro",
                            "name": "Pro",
                            "effort": {"supported_levels": ["high", "max"]},
                        },
                        {"id": "invalid model"},
                        {"id": "deepseek-flash"},
                    ]
                }
            )
        )
        result = ds.probe(self.key)
        self.assertTrue(result["available"])
        self.assertEqual(result["defaultModel"], "deepseek-flash")
        self.assertEqual(
            result["models"][0],
            dict(
                title="Pro",
                alias="",
                id="deepseek-v4-pro",
                efforts=["none", "high", "max"],
            ),
        )
        self.assertEqual(len(result["models"]), 2)
        self.assertEqual(self.client.call_args.args, ("api.deepseek.com",))
        method, path, data, headers = self.conn.request.call_args.args
        self.assertEqual((method, path, data), ("GET", "/models", None))
        self.assertEqual(headers["Authorization"], "Bearer " + self.key)
        self.assertNotIn(self.key, str(result))

    def test_failed_output_is_clean_before_preview_log_and_followup(self):
        for left, right in ((1, 10), (7_000, 7_000), (13_000, 0)):
            with self.subTest(left=left):
                self.outputs.clear()
                self.stage = self.root / "Runs" / uuid.uuid4().hex
                self.stage.mkdir(parents=True)
                chat = ds.Chat("demo", self.outputs.append, self.stage)
                chat.uid = "step"
                tools = ds.Tools(self.workspace, self.stage, "ask", lambda: False)
                call = tool(0, "read_file", path="example")
                tag = chat._start(call)[0]
                raw = "错误：" + "前" * left + " Authorization: Bearer " + self.key + "后" * right
                messages = []
                chat._result(tools, messages, call, raw, tag)
                self.assertNotIn(self.key, json.dumps([self.outputs, messages]))
                self.assertEqual(self.rendered()[0]["state"], "error")
                for entry in (self.stage / "ToolOutput").glob("*.txt"):
                    self.assertNotIn(self.key, entry.read_text())

    def test_currency_amounts_not_percentages(self):
        self.responses.append(
            Response(
                {
                    "is_available": True,
                    "balance_infos": [
                        {"currency": "CNY", "total_balance": "0.00"},
                        {"currency": "USD", "total_balance": "24.1250"},
                        {"currency": "USD", "total_balance": self.key},
                    ],
                }
            )
        )
        result = quota.read("deepseek", None, self.key)
        self.assertEqual(self.conn.request.call_args.args[:2], ("GET", "/user/balance"))
        self.assertEqual(
            result["windows"],
            [
                {"label": "美元", "detail": "$24.1250"},
                {"label": "人民币", "detail": "¥0.00"},
            ],
        )
        self.assertEqual(result["status"], "ok")
        self.assertNotIn(self.key, str(result))

    def test_no_key_skips_network_and_errors_never_expose_diagnostics(self):
        self.assertFalse(ds.probe("")["available"])
        self.assertEqual(ds.balance("")["status"], "login")
        self.client.assert_not_called()
        for status, expected in [
            (302, "unavailable"),
            (401, "login"),
            (403, "login"),
            (429, "limited"),
            (503, "unavailable"),
        ]:
            self.responses.extend(
                Response({"error": {"message": self.key}}, status) for _ in range(2)
            )
            report, balance = ds.probe(self.key), ds.balance(self.key)
            self.assertFalse(report["available"])
            self.assertEqual(balance["status"], expected)
            self.assertNotIn(self.key, str([report, balance]))
        self.assertEqual(self.conn.request.call_count, 10)
        self.conn.request.side_effect = OSError(self.key)
        self.assertNotIn(self.key, ds.probe(self.key)["message"])
        self.assertNotIn(self.key, ds.balance(self.key)["message"])

    def test_stream_resume_and_reasoning_is_transient(self):
        usage = {
            "usage": {
                "prompt_tokens": 15,
                "completion_tokens": 9,
                "prompt_cache_hit_tokens": 5,
            }
        }
        self.responses.extend(
            [
                sse(
                    {"reasoning_content": "INTERNAL_SENTINEL"},
                    "看过",
                    "代码了。",
                    {"finish": "stop"},
                    usage,
                ),
                sse("我记得。", {"finish": "stop"}),
            ]
        )
        first = self.ask(effort="max")
        self.assertEqual(self.body()["model"], "deepseek-flash")
        self.assertEqual(self.body()["reasoning_effort"], "max")
        self.assertTrue(self.body()["stream_options"]["include_usage"])
        self.assertEqual(first["usage"]["cache_read_input_tokens"], 5)
        self.assertEqual(first["usage"]["output_tokens"], 9)
        turn = {"blocks": [], "_mid": "m0", "_seq": 0, "native": ""}
        for frame in self.outputs:
            frames.reduce_frame(turn, frame)
        self.assertEqual([b["body"] for b in turn["blocks"]], ["看过代码了。"])
        self.ask(
            "还记得吗？",
            native=first["session_id"],
            effort="none",
            model="deepseek-v4-pro",
        )
        next_body = self.body(1)
        self.assertEqual(next_body["thinking"], {"type": "disabled"})
        self.assertNotIn("reasoning_effort", next_body)
        self.assertEqual(next_body["model"], "deepseek-v4-pro")
        self.assertIn("看过代码了。", str(next_body["messages"]))
        self.assertIn("介绍当前项目", str(next_body["messages"]))
        self.assertIn("还记得吗？", str(next_body["messages"][-1]))
        for data in [
            str(self.outputs),
            str(next_body),
            *(p.read_text() for p in self.workspace.parent.glob("*.json")),
        ]:
            self.assertNotIn("INTERNAL_SENTINEL", data)
            self.assertNotIn(self.key, data)

    def test_consultation_replays_by_source_not_a_user_text_prefix(self):
        question = "问问 GPT 这个测试怎么做"
        prefix = "Liny 已实际询问 ChatGPT。这是我粘贴的示例。"
        self.responses.append(sse("结论", {"finish": "stop"}))
        with patch("consultation.ask_chatgpt", return_value=("gpt-test", "仅作参考")):
            self.ask(question, chatgpt=dict(enabled=True))
        messages = self.body()["messages"]
        self.assertEqual([m["content"] for m in messages if m["role"] == "user"], [question])
        path = self.workspace.parent / (self.stage.name + ".json")
        data = json.loads(path.read_bytes())
        self.assertEqual(data["user"]["content"], question)
        self.assertEqual(data["followups"][0]["source"], "consultation")
        data["followups"].append(dict(role="user", content=prefix))
        path.write_text(json.dumps(data))
        history = ds.History(self.workspace.parent, self.stage.name)
        self.assertEqual(history.messages[1]["provider"], "codex")
        self.assertEqual(history.messages[2]["kind"], "steer")
        self.assertEqual([m["content"] for m in history.replay(10000) if m["role"] == "user"],
                         [question, prefix])

    def test_direct_consult_and_plain_mentions(self):
        with patch("consultation.ask_chatgpt", return_value=("gpt-test", "建议甲")) as ask:
            for question in (
                "问问 gpt，这个项目是干啥的", "让它去问一下GPT", "你能不能帮我问问 ChatGPT",
                "请 GPT 看看这两个方案", "顺便请教一下 Codex", "Ask GPT for a review",
            ):
                self.responses.append(sse("综合结论", {"finish": "stop"}))
                self.ask(question, chatgpt=dict(enabled=True))
                ask.assert_called_once()
                self.assertEqual(ask.call_args.args[2], question)
                self.assertIn("建议甲", str(self.body(-1)["messages"]))
                ask.reset_mock()
            for text in (
                "别问 GPT，你自己看看", "不要去问问 ChatGPT", "请问 GPT 是什么？",
                "解释一下“问问 GPT，这个项目是干啥的”", "把 `问问 gpt` 翻译成英语",
                "这个项目用了 ChatGPT 吗？", "检查 mygpt-server 的配置",
            ):
                self.responses.append(sse("普通回答", {"finish": "stop"}))
                self.ask(text, chatgpt=dict(enabled=True))
                ask.assert_not_called()

    def test_consult_from_deepseek_tool_only_once_and_retains_answer(self):
        calls = [
            dict(index=i, id=f"call-{i}", type="function",
                 function=dict(name="ask_chatgpt", arguments="{}"))
            for i in range(2)
        ]
        self.responses.extend([
            sse({"tool_calls": calls, "finish": "tool_calls"}),
            sse("综合结果", {"finish": "stop"}), sse("继续讨论", {"finish": "stop"}),
        ])
        with patch("consultation.ask_chatgpt", return_value=("gpt-test", "独立答复")) as ask:
            result = self.ask("我想听听 ChatGPT 的看法。", chatgpt=dict(enabled=True))
            self.assertIn("ask_chatgpt", str(self.body(0)["tools"]))
            self.assertNotIn("ask_chatgpt", str(self.body(1)["tools"]))
            self.assertIn("独立答复", self.body(1)["messages"][-1]["content"])
            self.assertEqual(self.body(1)["messages"][-1]["role"], "tool")
            self.ask("继续", native=result["session_id"], chatgpt=dict(enabled=True))
            self.assertEqual(str(self.body(2)["messages"]).count("独立答复"), 1)
            ask.assert_called_once()

    def test_consult_on_steering_uses_latest_request_and_original_topic(self):
        self.responses.append(sse("收到", {"finish": "stop"}))
        mid = uuid.uuid4().hex

        def add(frame):
            if frame["type"] == "system":
                self.assertTrue(self.steer(mid, "再问问 GPT", image=True))

        with patch("consultation.ask_chatgpt", return_value=("gpt-test", "独立意见")) as ask:
            self.ask("讨论布局", chatgpt=dict(enabled=True), on_frame=add)
            ask.assert_called_once()
            self.assertEqual(ask.call_args.args[2], "再问问 GPT")
            self.assertIn("讨论布局", ask.call_args.args[3])
            self.assertIn("独立意见", str(self.body()["messages"][-1]))
            self.assertEqual(self.receipts(), [dict(type="steer_ack", id=mid, accepted=True)])

    def test_pronoun_requires_a_preceding_consultation(self):
        with patch("consultation.ask_chatgpt", return_value=("gpt-test", "第二个意见")) as ask:
            for follow_up in (False, True):
                self.responses.append(sse("收到", {"finish": "stop"}))
                self.ask("再问问它，理由呢？", chatgpt=dict(enabled=True, followUp=follow_up))
                self.assertEqual(ask.call_count, int(follow_up))

    def test_unavailable_consult_has_no_successful_answer(self):
        with patch("consultation.ask_chatgpt", side_effect=ds.PublicError("连接失败")) as ask:
            for enabled in (False, True):
                self.responses.append(sse("未取得答复", {"finish": "stop"}))
                self.ask("去问一下 GPT", chatgpt=dict(enabled=enabled))
                self.assertEqual(ask.call_count, int(enabled))
                card = [f for f in self.outputs if f["type"] == "consult"][-1]
                self.assertEqual(card["state"], "error")
                self.assertIn("连接失败" if enabled else "已停用", card["answer"])
                self.assertIn("未能获取", str(self.body(-1)["messages"]))

    def test_split_calls_return_reasoning_only_inside_current_tool_loop(self):
        (self.workspace / "hello.txt").write_text("你好")
        first = {
            "index": 0,
            "type": "function",
            "id": "call-1",
            "function": {"name": "read_file", "arguments": '{"path":'},
        }
        tail = {"index": 0, "function": {"arguments": '"hello.txt"}'}}
        second = {
            "index": 1,
            "id": "call-2",
            "function": {"name": "list_directory", "arguments": "{}"},
        }
        usage = {"usage": {"prompt_tokens": 11, "completion_tokens": 7}}
        self.responses.extend(
            [
                sse(
                    {"reasoning_content": "not-for-ui"},
                    {"tool_calls": [first]},
                    {"tool_calls": [tail, second]},
                    {"finish": "tool_calls"},
                    usage,
                ),
                sse("已读", {"finish": "stop"}, usage),
            ]
        )
        result = self.ask()
        self.assertEqual(result["num_turns"], 2)
        self.assertEqual(result["usage"]["input_tokens"], 22)
        self.assertNotIn("not-for-ui", str(self.outputs))
        msgs = self.body(1)["messages"]
        self.assertEqual(msgs[-3]["reasoning_content"], "not-for-ui")
        self.assertEqual(
            msgs[-2], {"role": "tool", "tool_call_id": "call-1", "content": "你好"}
        )
        self.assertIn("hello.txt", msgs[-1]["content"])
        self.assertNotIn(
            "not-for-ui", next(self.workspace.parent.glob("*.json")).read_text()
        )

    def test_invalid_stream_does_not_commit_history_or_retry(self):
        self.responses.extend(
            [
                Response({"error": {"message": self.key}}, 402),
                sse("不完整", {"finish": "stop"}, end=False),
                sse("截断", {"finish": "length"}),
                Response(b"data: not-json\n"),
                Response(b'data: {"error":"private"}\n'),
                sse({"finish": "stop"}),
            ]
        )
        count = len(self.responses)
        for _ in range(count):
            with self.assertRaises(ds.PublicError) as failure:
                self.ask()
            self.assertNotIn(self.key, str(failure.exception))
        self.assertEqual(self.conn.request.call_count, count)
        self.assertFalse(list(self.workspace.parent.glob("*.json")))
        self.assertFalse(any(f["type"] == "result" for f in self.outputs))

    def test_input_preserves_image_order_and_no_stale_history_fallback(self):
        msg = ds._user(
            {
                "message": {
                    "content": [
                        {"type": "text", "text": "前文"},
                        {
                            "type": "image",
                            "source": {"media_type": "image/png", "data": "ZmFrZQ=="},
                        },
                        {"type": "text", "text": "问题"},
                    ]
                }
            }
        )
        self.assertEqual(
            msg["content"][1],
            {
                "type": "image_url",
                "image_url": {"url": "data:image/png;base64,ZmFrZQ=="},
            },
        )
        with self.assertRaisesRegex(ds.PublicError, "历史"):
            self.ask(native=uuid.uuid4().hex)
        self.client.assert_not_called()

    def test_stop_during_silent_connection(self):
        opened, release = threading.Event(), threading.Event()

        def blocked():
            opened.set()
            release.wait(5)
            return sse("不应发出", {"finish": "stop"})

        self.conn.getresponse.side_effect = blocked
        try:
            with self.assertRaisesRegex(ds.PublicError, "停止"):
                list(ds._events(self.key, {}, opened.is_set))
        finally:
            release.set()

    def test_steer_while_waiting_for_headers_shuts_down_old_stream(self):
        mid = uuid.uuid4().hex
        closed = threading.Event()
        self.conn.sock.shutdown.side_effect = lambda *_: closed.set()

        def respond():
            if self.conn.request.call_count == 1:
                self.steer(mid, "改成摘要")
                closed.wait(3)
                return sse("过期文字", {"finish": "stop"})
            return sse("这是摘要", {"finish": "stop"})

        self.conn.getresponse.side_effect = respond
        self.ask()
        self.assertTrue(closed.is_set())
        self.assertEqual(self.conn.request.call_count, 2)
        self.assertNotIn("改成摘要", str(self.body()))
        self.assertEqual(self.body(1)["messages"][-1]["content"], "改成摘要")
        self.assertNotIn("过期文字", str(self.outputs))
        self.assertEqual(
            self.receipts(), [dict(type="steer_ack", id=mid, accepted=True)]
        )

    def test_guidance_retains_partial_text_images_order_and_history(self):
        first, second = uuid.uuid4().hex, uuid.uuid4().hex
        self.responses.extend(
            [
                sse(
                    {"reasoning_content": "private-fragment"},
                    "已读文件",
                    "过期回复",
                    {"finish": "stop"},
                ),
                sse("按图修改", {"finish": "stop"}),
                sse("记得", {"finish": "stop"}),
            ]
        )

        def steer_on_text(frame):
            if frame.get("event", {}).get("delta", {}).get("text") == "已读文件":
                self.assertTrue(self.steer(first, "改成蓝色"))
                self.assertTrue(self.steer(first, "重复提交"))
                self.assertTrue(self.steer(second, "参考图片", image=True))
                self.assertEqual(self.receipts(), [])

        result = self.ask(on_frame=steer_on_text)
        self.assertEqual(result["num_turns"], 2)
        self.assertEqual(
            self.receipts(),
            [dict(type="steer_ack", id=mid, accepted=True) for mid in (first, second)],
        )
        self.assertFalse(self.steer(uuid.uuid4().hex, "太晚"))
        messages = self.body(1)["messages"]
        self.assertIn("已读文件", str(messages))
        self.assertEqual(messages[-2]["content"], "改成蓝色")
        self.assertEqual(messages[-1]["content"][1]["type"], "image_url")
        turn = {"blocks": [], "_mid": "m0", "_seq": 0, "native": ""}
        for frame in self.outputs:
            frames.reduce_frame(turn, frame)
        self.assertEqual([b["body"] for b in turn["blocks"]], ["已读文件", "按图修改"])
        self.ask("记得上一轮吗", native=result["session_id"])
        history = str(self.body(2)["messages"])
        for visible in ("介绍当前项目", "已读文件", "改成蓝色", "参考图片", "按图修改"):
            self.assertEqual(history.count(visible), 1)
        for absent in ("private-fragment", "过期回复", "重复提交"):
            self.assertNotIn(absent, str([messages, history, self.outputs]))

    def test_no_delivery_receipt_on_error_or_empty_response(self):
        for response in (
            Response({}, 402),
            Response(b'data: {"error": "private"}\n'),
            sse({"role": "assistant"}, {"finish": "stop"}),
            sse({"content": "拦截说明", "finish": "content_filter"}),
            sse({"tool_calls": [{"bad": "invalid"}]}),
        ):
            self.responses.append(response)
            with self.assertRaises(ds.PublicError):
                self.ask(
                    on_frame=lambda f: f["type"] == "system"
                    and self.steer(uuid.uuid4().hex, "先说明原因")
                )
            self.assertEqual(self.receipts(), [])
        self.assertFalse(list(self.workspace.parent.glob("*.json")))

    def test_input_arriving_between_done_and_final_close_continues_same_job(self):
        mid = uuid.uuid4().hex
        self.responses.extend(
            [sse("第一段", {"finish": "stop"}), sse("第二段", {"finish": "stop"})]
        )
        drain = ds.Inbox.drain

        def inject(inbox, final=False):
            if final and self.conn.request.call_count == 1:
                self.assertTrue(self.steer(mid, "继续说明"))
            return drain(inbox, final)

        with patch.object(ds.Inbox, "drain", inject):
            result = self.ask()
        self.assertEqual(result["num_turns"], 2)
        self.assertEqual(self.body(1)["messages"][-1]["content"], "继续说明")
        self.assertEqual(
            self.receipts(), [dict(type="steer_ack", id=mid, accepted=True)]
        )
        self.assertFalse(self.steer(uuid.uuid4().hex, "结束后"))
        self.assertEqual(len(list(self.workspace.parent.glob("*.json"))), 1)

    def test_steer_during_tools_skips_unstarted_calls_and_retains_results(self):
        mid = uuid.uuid4().hex

        def call(index, text):
            return dict(
                index=index,
                id=f"call-{index}",
                function=dict(
                    name="write_file",
                    arguments=json.dumps({"path": "demo", "content": text}),
                ),
            )

        self.responses.extend(
            [
                sse(
                    {
                        "tool_calls": [call(0, "保留"), call(1, "过期")],
                        "finish": "tool_calls",
                    }
                ),
                sse({"tool_calls": [call(0, "新指示")], "finish": "tool_calls"}),
                sse("已完成", {"finish": "stop"}),
            ]
        )

        def during_tools(frame):
            if frame["type"] == "user" and not self.receipts():
                self.assertTrue(self.steer(mid, "请调整后续操作"))

        self.ask(mode="edit", on_frame=during_tools)
        messages = self.body(1)["messages"]
        self.assertEqual([x["role"] for x in messages[-3:]], ["tool", "tool", "user"])
        self.assertIn("已写入", messages[-3]["content"])
        self.assertIn("未执行", messages[-2]["content"])
        self.assertEqual(messages[-2]["tool_call_id"], "call-1")
        self.assertEqual(messages[-1]["content"], "请调整后续操作")
        tags = [
            f["message"]["content"][0]["id"]
            for f in self.outputs
            if f["type"] == "assistant"
        ]
        self.assertEqual(len(set(tags)), 2)
        self.assertEqual((self.workspace / "demo").read_text(), "新指示")
        self.assertEqual(
            self.receipts(), [dict(type="steer_ack", id=mid, accepted=True)]
        )
