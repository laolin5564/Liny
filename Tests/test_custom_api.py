"""Protocol fixtures served over loopback only, without real accounts or project data."""

from __future__ import annotations

import json
import os
import ssl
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

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import custom_api as api
import custom_api_http
import localrun
import provider_registry as providers
from provider_stream import PublicError


def sse(*items):
    lines = [": ping"]
    for item in items:
        if isinstance(item, dict):
            item = json.dumps(item, ensure_ascii=False)
        lines.append("data: " + item)
    return ("\n\n".join(lines) + "\n\n").encode()


def chunk(delta=None, stop=None):
    return {"choices": [{"index": 0, "delta": delta or {}, "finish_reason": stop}]}


def completion(text):
    return {"choices": [{"message": {"role": "assistant", "content": text}, "finish_reason": "stop"}]}


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def handle_request(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.records.append((self.command, self.path, self.headers, json.loads(body) if body else None))
        if not self.server.replies:
            self.send_error(500)
            return
        reply = self.server.replies.pop(0)
        if callable(reply):
            reply = reply()
        status, reply = reply if isinstance(reply, tuple) else (200, reply)
        stream = isinstance(reply, bytes)
        data = reply if stream else json.dumps(reply).encode()
        try:
            self.send_response(status)
            if status == 302:
                self.send_header("Location", "/must-not-follow")
            self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            # The cancellation and steering tests intentionally close a live socket.
            pass

    do_GET = do_POST = handle_request


class CustomAPITests(unittest.TestCase):
    def setUp(self):
        server = self.enterContext(ThreadingHTTPServer(("127.0.0.1", 0), Endpoint))
        self.records = server.records = []
        self.replies = server.replies = []
        thread = threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.workspace = self.root / "LocalSessions" / "demo-local" / uuid.uuid4().hex / "workspace"
        self.workspace.mkdir(parents=True)
        self.key = "fixture-" + uuid.uuid4().hex
        self.profile = dict(
            id="demo-local", title="示例模型", baseURL=f"http://127.0.0.1:{server.server_port}/gateway/v1/",
            protocol="openai", apiKey=self.key, models=["owner/model:tag"],
        )
        self.enterContext(patch.object(providers, "_PROVIDERS", providers._PROVIDERS.copy()))
        providers.install_custom(providers.prepare_custom([self.profile]))
        self.events = []

    def send(self, text="初始输入", *, image=False, cancelled=lambda: False, on_frame=None, **opts):
        self.stage = self.root / "Runs" / uuid.uuid4().hex
        self.stage.mkdir(parents=True)
        parts = [{"type": "text", "text": text}]
        if image:
            parts.append(dict(type="image", source=dict(media_type="image/png", data="ZmFrZQ==")))
        message = {"message": {"role": "user", "content": parts}}

        def emit(frame):
            self.events.append(frame)
            if on_frame:
                on_frame(frame)

        providers.run_local(
            self.workspace, self.stage, message,
            dict(provider="demo-local", model="", mode="ask") | opts, emit, cancelled, profile=self.profile,
        )
        return self.events[-1] if self.events else None

    def checkpoint(self):
        return json.loads((self.workspace.parent / (self.stage.name + ".json")).read_bytes())

    def public(self):
        history = "".join(p.read_text() for p in self.workspace.parent.glob("*.json"))
        return str(self.events) + history

    def test_validation_and_local_catalog(self):
        profile = self.profile | dict(
            title="  备用服务 ", models=[" data/set:v1.0 ", "data/set:v1.0", "local[1m]"],
            discard="should not be serialized",
        )
        clean = api.validate(profile)
        self.assertNotIn("discard", clean)
        self.assertTrue(clean["stream"] and clean["tools"])
        self.assertEqual(clean["title"], "备用服务")
        self.assertEqual(clean["models"], ["data/set:v1.0", "local[1m]"])
        self.assertEqual(clean["baseURL"], self.profile["baseURL"][:-1])
        self.assertEqual(api.validate(profile | {"baseURL": "http://[::1]:8080"})["baseURL"], "http://[::1]:8080")
        result = api.probe(profile)
        self.assertTrue(result["available"])
        self.assertEqual(result["defaultModel"], "data/set:v1.0")
        self.assertEqual([item["id"] for item in result["models"]], clean["models"])
        self.assertNotIn(self.key, str(result))
        self.assertFalse(self.records)

    def test_bad_config_never_interpolates_private_fields(self):
        cases = {
            "id": ["Demo", "demo/path", "1_bad", ".demo", "", {"id": 1}],
            "title": ["", "两\n行"],
            "protocol": [None, "unknown"],
            "baseURL": [
                "ftp://localhost", "http://", "https://a:65536/", "http://[::1]extra:3",
                "http://host\\sub", "http://host\n/path", "http://host/#x", "https://host:",
                "http://host/?key=" + self.key, "http://u:" + self.key + "@localhost",
            ],
            "stream": ["true", 0],
            "tools": [None, 1],
            "models": ["one", [], [None], ["a//b"], ["a/../b"], ["a?key=x"], ["a b"]],
            "apiKey": [12, self.key + "\nother: x", "空 格"],
        }
        for field, items in cases.items():
            for item in items:
                with self.subTest(field=field), self.assertRaises(ValueError) as error:
                    api.validate(self.profile | {field: item})
                self.assertNotIn(self.key, str(error.exception))
        for item in ["deepseek-chat", "model@preview", "Q_4+1.2", "vendor/a:b", "a.b~v1", "demo[1m]"]:
            self.assertEqual(api.validate_model(item), item)
        self.assertFalse(self.records)

    def test_openai_catalog_skips_invalid_entries_and_untrusted_metadata(self):
        self.replies.append({"data": [
            {"id": "vendor/test:tag", "name": "主模型", "secret": self.key},
            {"id": "../invalid"}, "bad", {}, {"id": self.key}, {"id": "second", "name": self.key},
        ]})
        report = api.probe(self.profile | {"models": []})
        self.assertEqual([item["title"] for item in report["models"]], ["主模型", "second"])
        self.assertNotIn(self.key, str(report))
        method, path, headers, body = self.records[0]
        self.assertEqual((method, path, body), ("GET", "/gateway/v1/models", None))
        self.assertEqual(headers["Authorization"], "Bearer " + self.key)
        self.assertNotIn("x-api-key", headers)

    def test_model_listing_auth_paging_and_generation_filter(self):
        self.replies.extend([
            {"data": [{"id": "a", "display_name": "A"}], "last_id": "a/b", "has_more": True},
            {"data": [{"id": "b"}]},
            {"models": [
                {"name": "models/embedding", "supportedGenerationMethods": ["embedContent"]},
                {"name": "models/demo", "displayName": "可对话", "supportedGenerationMethods": ["generateContent"]},
            ], "nextPageToken": "a&b"},
            {"models": [{"name": "models/demo-2"}], "nextPageToken": "a&b"},
        ])
        anth = api.probe(self.profile | dict(protocol="anthropic", models=[]))
        gem = api.probe(self.profile | dict(protocol="gemini", models=[]))
        self.assertEqual([m["title"] for m in anth["models"]], ["A", "b"])
        self.assertEqual([m["id"] for m in gem["models"]], ["demo", "demo-2"])
        self.assertEqual(self.records[1][1], "/gateway/v1/models?after_id=a%2Fb")
        self.assertEqual(self.records[3][1], "/gateway/v1/models?pageToken=a%26b")
        for index, (_, path, headers, _) in enumerate(self.records):
            header = "x-api-key" if index < 2 else "x-goog-api-key"
            self.assertNotIn(self.key, path)
            self.assertEqual(headers[header], self.key)
            self.assertNotIn("Authorization", headers)

    def test_errors_and_redirects_do_not_forward_secrets(self):
        for status in (302, 401, 404, 429, 500):
            self.replies.append((status, {"error": self.key}))
            report = api.probe(self.profile | {"models": []})
            self.assertFalse(report["available"])
            self.assertIn(str(status), report["message"])
            self.assertNotIn(self.key, str(report))
        for data in [{"data": []}, {"error": self.key}, b"bad-json", [self.key]]:
            self.replies.append(data)
            report = api.probe(self.profile | {"models": []})
            self.assertFalse(report["available"])
            self.assertNotIn(self.key, str(report))
        self.replies.append((401, {"error": {"message": self.key}}))
        with self.assertRaisesRegex(PublicError, "401") as failure:
            self.send()
        self.assertNotIn(self.key, str(failure.exception) + self.public())
        self.assertEqual(len(self.records), 10)
        self.assertTrue(all("/must-not-follow" not in path for _, path, *_ in self.records))

    def test_openai_streaming_tools_usage_images_and_resume(self):
        first = dict(index=0, id="call-0", function={"name": "write_", "arguments": '{"path":"note",'})
        last = dict(index=0, function={"name": "file", "arguments": '"content":"新内容"}'})
        self.replies.extend([
            sse(
                chunk(dict(reasoning_content="private-reasoning", tool_calls=[first])),
                chunk(dict(tool_calls=[last]), "tool_calls"),
                {"choices": [], "usage": {"prompt_tokens": 12, "completion_tokens": 4}},
                "[DONE]",
            ),
            sse(
                chunk({"content": "写入" + self.key[:10]}),
                chunk({"content": self.key[10:] + "完成"}, "stop"),
                {"choices": [], "usage": {
                    "prompt_tokens": 21, "completion_tokens": 3, "prompt_tokens_details": {"cached_tokens": 5},
                }},
                "[DONE]",
            ),
            completion("第二轮正常"),
        ])
        result = self.send(mode="edit", image=True)
        self.assertEqual(result["num_turns"], 2)
        self.assertEqual(result["usage"], {
            "input_tokens": 33, "output_tokens": 7, "cache_read_input_tokens": 5, "cache_creation_input_tokens": 0,
        })
        self.assertEqual((self.workspace / "note").read_text(), "新内容")
        self.assertEqual(self.checkpoint()["answer"], "写入〔密钥已隐藏〕完成")
        method, path, headers, first = self.records[0]
        self.assertEqual((method, path), ("POST", "/gateway/v1/chat/completions"))
        self.assertEqual(headers["Authorization"], "Bearer " + self.key)
        self.assertEqual(first["messages"][0]["content"][1]["image_url"]["url"], "data:image/png;base64,ZmFrZQ==")
        self.assertEqual(first["model"], "owner/model:tag")
        self.assertTrue(first["stream_options"]["include_usage"])
        second = self.records[1][-1]["messages"]
        self.assertEqual(second[-1]["tool_call_id"], "call-0")
        self.assertIn("已写入", second[-1]["content"])
        self.assertEqual(second[-2]["reasoning_content"], "private-reasoning")
        self.send("继续", native=result["session_id"])
        last = self.records[2][-1]["messages"]
        self.assertIn("写入〔密钥已隐藏〕完成", last[0]["content"])
        self.assertNotIn("base64,", str(last))
        self.assertEqual(last[-1]["content"], "继续")
        self.assertNotIn(self.key, self.public() + str([item[-1] for item in self.records]))
        self.assertNotIn("private-reasoning", self.public() + str(last))
        self.assertNotIn("DeepSeek", str(last))

    def test_versioned_runtime_and_user_are_separate_over_http(self):
        text = "  推送上线吧\n\n保留空行  "
        req = dict(version=1, user=dict(text=text, attachments=[]),
                   runtime=dict(instructions="只读规则", role="host"), context=[],
                   capabilities=dict(internal_tools=False))
        responses = {
            "openai": {"choices":[{"message":{"content":"完成"}}]},
            "anthropic": {"type":"message","content":[{"type":"text","text":"完成"}],"stop_reason":"end_turn"},
            "gemini": {"candidates":[{"content":{"parts":[{"text":"完成"}]},"finishReason":"STOP"}]},
        }
        for protocol, response in responses.items():
            with self.subTest(protocol=protocol):
                self.profile.update(protocol=protocol, stream=False, tools=False)
                self.replies.append(response)
                self.send(text, request=req)
                body = self.records[-1][-1]
                self.assertNotIn("tools", body)
                if protocol == "openai":
                    self.assertEqual(body["messages"], [dict(role="system", content="只读规则"), dict(role="user", content=text)])
                elif protocol == "anthropic":
                    self.assertEqual(body["system"], "只读规则")
                    self.assertEqual(body["messages"], [dict(role="user", content=[dict(type="text", text=text)])])
                else:
                    self.assertEqual(body["systemInstruction"], dict(parts=[dict(text="只读规则")]))
                    self.assertEqual(body["contents"], [dict(role="user", parts=[dict(text=text)])])

    def test_keyless_text_only_service_and_manual_model_override(self):
        self.profile.update(apiKey="", stream=False, tools=False, maxTokens=37)
        self.replies.append({"choices": [{"message": {"content": "本地回复"}}]})
        self.send(model="owner/model:other")
        _, _, headers, body = self.records[0]
        self.assertFalse(body["stream"])
        self.assertNotIn("tools", body)
        self.assertNotIn("stream_options", body)
        self.assertNotIn("max_tokens", body)
        self.assertNotIn("Authorization", headers)
        self.assertEqual(body["model"], "owner/model:other")
        self.assertEqual(self.checkpoint()["answer"], "本地回复")

    def test_anthropic_tool_fragmentation_image_and_native_blocks(self):
        self.profile.update(protocol="anthropic", models=["demo-anthropic"], maxTokens=4096)
        (self.workspace / "demo").write_text("示例内容")
        self.replies.extend([
            sse(
                {"type": "message_start", "message": {"usage": {"input_tokens": 8, "cache_creation_input_tokens": 2}}},
                {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "hidden-note"}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "hidden-sig"}},
                {"type": "content_block_stop", "index": 0},
                {"type": "content_block_start", "index": 1, "content_block": {
                    "type": "tool_use", "id": "tool_1", "name": "read_file", "input": {},
                }},
                {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '{"path":'}},
                {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '"demo"}'}},
                {"type": "content_block_stop", "index": 1},
                {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 3}},
                {"type": "message_stop"},
            ),
            {"type": "message", "content": [{"type": "text", "text": "读好了"}], "stop_reason": "end_turn",
             "usage": {"input_tokens": 9, "output_tokens": 2}},
        ])
        result = self.send(image=True)
        self.assertEqual(result["usage"]["input_tokens"], 17)
        self.assertEqual(result["usage"]["output_tokens"], 5)
        self.assertEqual(result["usage"]["cache_creation_input_tokens"], 2)
        _, path, headers, body = self.records[0]
        self.assertEqual(path, "/gateway/v1/messages")
        self.assertEqual(headers["x-api-key"], self.key)
        self.assertIn("anthropic-version", headers)
        self.assertNotIn("Authorization", headers)
        self.assertEqual(body["max_tokens"], 4096)
        self.assertIn("input_schema", body["tools"][0])
        self.assertEqual(body["messages"][0]["content"][1]["source"]["data"], "ZmFrZQ==")
        second = self.records[1][-1]["messages"]
        self.assertEqual(second[-2]["content"][0]["signature"], "hidden-sig")
        self.assertEqual(second[-2]["content"][1]["input"], {"path": "demo"})
        self.assertEqual(second[-1], {"role": "user", "content": [{
            "type": "tool_result", "tool_use_id": "tool_1", "content": "示例内容", "is_error": False,
        }]})
        self.assertEqual(self.checkpoint()["answer"], "读好了")
        self.assertNotIn("hidden-", self.public())
        self.assertNotIn(self.key, self.public())

    def test_anthropic_default_tokens_and_text_stream(self):
        self.profile.update(protocol="anthropic")
        self.assertEqual(api.validate(self.profile)["maxTokens"], 8192)
        for value in [True, 0, -1, "1024", 2.5]:
            with self.assertRaises(ValueError):
                api.validate(self.profile | {"maxTokens": value})
        self.replies.append(sse(
            {"type": "message_start", "message": {"usage": {"input_tokens": 7}}},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "收到"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}},
            {"type": "message_stop"},
        ))
        self.send()
        self.assertEqual(self.records[0][-1]["max_tokens"], 8192)
        self.assertEqual(self.checkpoint()["answer"], "收到")

    def test_gemini_parallel_calls_thought_signatures_and_nonstream(self):
        self.profile.update(protocol="gemini", models=["models/demo"])
        parts = [
            {"thought": True, "text": "hidden-thought"},
            {"thoughtSignature": "hidden-signature", "functionCall": {"name": "list_directory", "args": {}, "id": "uuid1"}},
            {"functionCall": {"name": "read_file", "args": {"path": "absent"}}},
        ]
        self.replies.extend([
            sse({"candidates": [{"content": {"parts": parts}, "finishReason": "STOP"}]}),
            sse(
                {"candidates": [{"content": {"parts": [{"text": "分析"}]}}]},
                {"candidates": [{"content": {"parts": [{"text": "完毕"}]}, "finishReason": "STOP"}],
                 "usageMetadata": {"promptTokenCount": 15, "candidatesTokenCount": 5,
                                   "cachedContentTokenCount": 2, "thoughtsTokenCount": 3}},
            ),
            {"candidates": [{"content": {"parts": [{"text": "普通响应"}]}, "finishReason": "STOP"}]},
        ])
        result = self.send(image=True)
        self.assertEqual(result["usage"]["input_tokens"], 15)
        self.assertEqual(result["usage"]["output_tokens"], 8)
        self.assertEqual(result["usage"]["cache_read_input_tokens"], 2)
        _, path, headers, body = self.records[0]
        self.assertEqual(path, "/gateway/v1/models/demo:streamGenerateContent?alt=sse")
        self.assertEqual(headers["x-goog-api-key"], self.key)
        self.assertNotIn("Authorization", headers)
        self.assertIn("parametersJsonSchema", body["tools"][0]["functionDeclarations"][0])
        self.assertEqual(body["contents"][0]["parts"][1]["inlineData"]["mimeType"], "image/png")
        second = self.records[1][-1]["contents"]
        self.assertEqual(second[-2], {"role": "model", "parts": parts})
        first, last = [part["functionResponse"] for part in second[-1]["parts"]]
        self.assertEqual(first, {"id": "uuid1", "name": "list_directory", "response": {"output": "空目录。"}})
        self.assertNotIn("id", last)
        self.assertIn("error", last["response"])
        self.assertEqual(self.checkpoint()["answer"], "分析完毕")
        self.profile["stream"] = False
        self.send("下一轮", native=result["session_id"])
        self.assertEqual(self.records[2][1], "/gateway/v1/models/demo:generateContent")
        self.assertEqual(self.checkpoint()["answer"], "普通响应")
        self.assertNotIn("hidden-", self.public() + str(self.records[2][-1]))
        self.assertNotIn(self.key, self.public())

    def test_no_execution_on_incomplete_unexpected_or_malformed_calls(self):
        fn = dict(name="write_file", arguments='{"path":"stale","content":"bad"}')
        call = dict(id="stale", function=fn)
        bad = [
            sse(chunk({"tool_calls": [call]})),
            sse(chunk({"tool_calls": [call]}, "length"), "[DONE]"),
            sse(chunk({"tool_calls": [call, call]}, "tool_calls"), "[DONE]"),
            sse(chunk({"tool_calls": [call]}, "tool_calls"), {"error": self.key}),
            b"data: invalid\n\n",
        ]
        for reply in bad:
            self.replies.append(reply)
            with self.assertRaises(PublicError) as exc:
                self.send(mode="edit")
            self.assertNotIn(self.key, str(exc.exception) + self.public())
        self.profile["tools"] = False
        self.replies.append(sse(chunk({"tool_calls": [call]}, "tool_calls")))
        with self.assertRaisesRegex(PublicError, "工具"):
            self.send()
        self.assertFalse(list(self.workspace.iterdir()))
        self.assertFalse(list(self.workspace.parent.glob("*.json")))

    def test_interrupted_reply_keeps_redacted_text_without_running_tools(self):
        key = "sk-" + self.key
        self.profile["apiKey"] = key
        call = dict(id="unfinished", function=dict(name="write_file", arguments='{"path":"stale","content":"bad"}'))
        for reason, end, error in (
            ("length", "[DONE]", "输出上限"),
            ("tool_calls", {"error": key}, "无法解析"),
        ):
            with self.subTest(reason=reason):
                self.events.clear()
                self.replies.append(sse(
                    chunk({"content": "小船🛶" + key[:7]}),
                    chunk({"content": key[7:] + "task", "tool_calls": [call]}, reason),
                    end,
                ))
                with self.assertRaisesRegex(PublicError, error) as failure:
                    self.send(mode="edit")
                text = "".join(frame.get("event", {}).get("delta", {}).get("text", "") for frame in self.events)
                self.assertEqual(text, "小船🛶〔密钥已隐藏〕task")
                self.assertNotIn(key, str(failure.exception) + self.public())
                self.assertFalse(any(frame["type"] == "result" for frame in self.events))
                self.assertFalse(list(self.workspace.iterdir()))
                self.assertFalse(list(self.workspace.parent.glob("*.json")))

    def test_tail_write_failure_preserves_original_error(self):
        self.profile["apiKey"] = "sk-" + self.key

        def reject_tail(frame):
            if frame.get("event", {}).get("delta", {}).get("text") == "sk":
                raise RuntimeError("写入失败")

        self.replies.extend(sse(chunk({"content": "task"}, reason)) for reason in ("length", "stop"))
        with self.assertRaisesRegex(PublicError, "输出上限"):
            self.send(on_frame=reject_tail)
        with self.assertRaisesRegex(RuntimeError, "写入失败"):
            self.send(on_frame=reject_tail)

    def test_failed_delta_does_not_emit_an_orphaned_tail(self):
        self.profile["apiKey"] = "sk-" + self.key
        self.replies.append(sse(chunk({"content": "task"}, "stop")))
        attempted = []

        def reject_delta(frame):
            if text := frame.get("event", {}).get("delta", {}).get("text"):
                attempted.append(text)
                raise RuntimeError("写入失败")

        with self.assertRaisesRegex(RuntimeError, "写入失败"):
            self.send(on_frame=reject_delta)
        self.assertEqual(attempted, ["ta"])

    def test_duplicate_gemini_id_and_truncated_anthropic_call_never_run(self):
        self.profile["protocol"] = "gemini"
        fn = {"name": "write_file", "id": "duplicate", "args": {"path": "sample", "content": "unsafe"}}
        self.replies.append({"candidates": [{
            "content": {"parts": [{"functionCall": fn}, {"functionCall": fn}]}, "finishReason": "STOP",
        }]})
        with self.assertRaises(PublicError):
            self.send(mode="edit")
        self.profile["protocol"] = "anthropic"
        self.replies.append(sse(
            {"type": "content_block_start", "index": 0, "content_block": {
                "type": "tool_use", "id": "unfinished", "name": fn["name"], "input": fn["args"],
            }},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "tool_use"}},
        ))
        with self.assertRaises(PublicError):
            self.send(mode="edit")
        self.assertFalse(list(self.workspace.iterdir()))
        self.assertFalse(list(self.workspace.parent.glob("*.json")))

    def test_mcp_and_builtin_consultation_are_provider_scoped(self):
        from test_deepseek_tools import SERVER

        server = dict(
            id="browser", name="测试服务", enabled=True, providers=["demo-local"],
            command=sys.executable, args=["-I", "-B", "-c", SERVER],
        )
        other = server | dict(id="desktop", providers=["deepseek"])
        (self.root / "Tools.json").write_text(json.dumps({"enabled": True, "servers": [server, other]}))
        echo = dict(id="e", function={"name": "browser_echo", "arguments": '{"word":"样例回声"}'})
        call = dict(id="g", function={"name": "ask_chatgpt", "arguments": "{}"})
        self.replies.extend([sse(chunk({"tool_calls": [echo, call]}, "tool_calls")), completion("结束")])
        self.send(mode="agent")
        declarations = [spec["function"]["name"] for spec in self.records[0][-1]["tools"]]
        self.assertIn("browser_echo", declarations)
        self.assertNotIn("desktop_echo", declarations)
        results = self.records[1][-1]["messages"][-2:]
        self.assertEqual(results[0]["content"], "样例回声")
        self.assertIn("当前模式没有该工具", results[1]["content"])
        self.assertFalse(any(item["type"] == "consult" for item in self.events))

    def test_cancel_while_server_holds_headers(self):
        started = threading.Event()
        release = threading.Event()

        def wait_to_reply():
            started.set()
            release.wait(3)
            return completion("不应到达")

        self.replies.append(wait_to_reply)
        try:
            with self.assertRaisesRegex(PublicError, "停止"):
                self.send(cancelled=started.is_set)
        finally:
            release.set()
        self.assertFalse(list(self.workspace.parent.glob("*.json")))
        self.assertFalse(any(item["type"] == "result" for item in self.events))

    def test_steering_supersedes_partial_reply_and_gets_one_receipt(self):
        mid = uuid.uuid4().hex
        self.replies.extend([sse(chunk({"content": "原回答"}), chunk({}, "stop")), completion("新回答")])

        def steer(frame):
            if frame.get("event", {}).get("delta", {}).get("text") != "原回答":
                return
            work = self.stage / ".local"
            work.mkdir()
            (work / "steer-open").touch()
            new = {"message": {"content": [{"type": "text", "text": "更新指示"}]}}
            (work / ("steer-0-" + mid)).write_text(json.dumps(new))

        self.send(on_frame=steer)
        self.assertEqual(self.records[1][-1]["messages"][-1]["content"], "更新指示")
        self.assertEqual(self.checkpoint()["answer"], "新回答")
        self.assertEqual([f for f in self.events if f["type"] == "steer_ack"], [
            {"type": "steer_ack", "id": mid, "accepted": True},
        ])

    def test_worker_pipe_duplicate_dispatch_and_download_without_saved_credentials(self):
        profile = self.profile
        second_key = "other-" + uuid.uuid4().hex
        alternate = profile | dict(id="another-provider", apiKey=second_key)
        profiles = providers.prepare_custom([profile, alternate])
        providers.install_custom(profiles)
        runner = localrun.LocalRunner(self.root)
        runner.profiles = profiles
        runner.deepseek_key = "unrelated-" + uuid.uuid4().hex
        sid, jid = uuid.uuid4().hex, uuid.uuid4().hex
        base = self.root / "Runs" / jid / "base"
        base.mkdir(parents=True)
        (base / "sample.txt").write_text("red")
        msg = {"message": {"content": [{"type": "text", "text": "将样例改成蓝色"}]}}
        options = dict(provider=profile["id"], model="", mode="agent", steer=True)
        call = dict(id="change", function={
            "name": "replace_text",
            "arguments": json.dumps(dict(path="sample.txt", old_text="red", new_text="blue")),
        })
        self.replies.extend([
            sse(chunk({"tool_calls": [call], "reasoning_content": "private-state"}, "tool_calls")),
            completion("已改为蓝色"),
        ])
        proxy = "http://proxy.invalid/" + uuid.uuid4().hex
        private_ca = str(self.root / "demo" / "private.pem")
        with (
            patch.dict(os.environ, {"HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "SSL_CERT_FILE": private_ca}),
            patch.object(localrun.subprocess, "Popen", wraps=subprocess.Popen) as launch,
        ):
            runner.dispatch(jid, sid, base, msg, options)
            runner.dispatch(jid, sid, base, msg, options)
        self.assertEqual(launch.call_count, 1)
        self.assertEqual(launch.call_args.kwargs["stdin"], subprocess.PIPE)
        self.assertNotIn(proxy, repr(launch.call_args))
        for secret in (self.key, second_key, runner.deepseek_key):
            self.assertNotIn(secret, repr(launch.call_args))
            self.assertNotIn(secret, str(providers.catalog()))
        end = time.monotonic() + 12
        while time.monotonic() < end:
            state, _, frames = runner.poll(jid, 0)
            if state not in {"starting", "running"}:
                break
            time.sleep(0.025)
        self.assertEqual(state, "ok", str(frames))
        self.assertEqual(len(self.records), 2)
        self.assertEqual(self.records[0][2]["Authorization"], "Bearer " + self.key)
        self.assertEqual(frames[-1]["type"], "result")
        self.assertEqual(frames[-1]["num_turns"], 2)
        self.assertEqual(frames[0]["model"], profile["models"][0])
        runner.download(jid, self.root / "result")
        self.assertEqual((self.root / "result" / "sample.txt").read_text(), "blue")
        self.assertEqual((base / "sample.txt").read_text(), "red")
        for secret in (self.key, second_key, runner.deepseek_key, private_ca, proxy, "private-state"):
            self.assertNotIn(secret, str(frames))
            for item in self.root.rglob("*"):
                if item.is_file():
                    self.assertNotIn(secret.encode(), item.read_bytes(), item.name)
        for _, path, headers, body in self.records:
            for private in (private_ca, proxy, second_key, runner.deepseek_key):
                self.assertNotIn(private, path + str(headers) + str(body))
        runner.cleanup(jid)

    def test_tls_verifies_endpoint_and_uses_system_pem_only_without_configured_roots(self):
        # Issue an ephemeral, test-only identity for this loopback server. Nothing
        # is installed into or read from a user's Keychain.
        cert = self.root / "test.pem"
        key = self.root / "test-key.pem"
        config = self.root / "test.cnf"
        config.write_text(
            "[req]\nprompt=no\ndistinguished_name=name\nx509_extensions=extensions\n"
            "[name]\nCN=127.0.0.1\n[extensions]\nsubjectAltName=IP:127.0.0.1\n"
            "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,digitalSignature,keyEncipherment\n"
            "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n"
        )
        subprocess.run([
            "/usr/bin/openssl", "req", "-x509", "-sha256", "-newkey", "rsa:2048", "-nodes",
            "-config", str(config), "-days", "1", "-out", str(cert), "-keyout", str(key),
        ], check=True, capture_output=True)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        server = self.enterContext(ThreadingHTTPServer(("127.0.0.1", 0), Endpoint))
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        server.records = []
        server.replies = [{"data": [{"id": "one"}]}, {"data": [{"id": "two"}]}]
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.shutdown)
        profile = self.profile | dict(baseURL=f"https://127.0.0.1:{server.server_port}", models=[])
        failure = api.probe(profile)
        self.assertFalse(failure["available"])
        self.assertIn("TLS", failure["message"])
        self.assertFalse(server.records)
        with patch.dict(os.environ, {"SSL_CERT_FILE": str(cert)}):
            trusted = api.probe(profile)
            self.assertEqual(trusted["defaultModel"], "one", str(trusted))
        with (
            patch.dict(os.environ, {"SSL_CERT_FILE": "", "SSL_CERT_DIR": ""}),
            patch.object(custom_api_http, "_SYSTEM_CA", str(cert)),
            patch.object(ssl, "create_default_context", side_effect=lambda: ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)),
        ):
            fallback = api.probe(profile)
            self.assertEqual(fallback["defaultModel"], "two", str(fallback))
            context = custom_api_http.tls_context()
            self.assertTrue(context.check_hostname)
            self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)
            with patch.dict(os.environ, {"SSL_CERT_DIR": str(self.root / "override")}):
                self.assertEqual(custom_api_http.tls_context().cert_store_stats()["x509_ca"], 0)
        for secret in (str(cert), str(key), self.key):
            self.assertNotIn(secret, str([failure, trusted, fallback]))
        self.assertEqual(len(server.records), 2)
        for _, path, headers, body in server.records:
            self.assertNotIn(str(cert), path + str(headers) + str(body))

    def test_failed_read_and_success_keep_separate_diagnostics_and_usage(self):
        import frames

        self.profile["protocol"] = "anthropic"
        (self.workspace / "present").write_text("可读内容")
        self.replies.extend([
            {"type": "message", "stop_reason": "tool_use", "content": [
                {"type": "tool_use", "id": name, "name": "read_file", "input": {"path": name}}
                for name in ("missing", "present")
            ], "usage": {"input_tokens": 11, "output_tokens": 5,
                         "cache_read_input_tokens": 7, "cache_creation_input_tokens": 3}},
            sse(
                {"type": "message_start", "message": {"usage": {
                    "input_tokens": 13, "output_tokens": 1, "cache_read_input_tokens": 8,
                }}},
                {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": "只读到一份"}},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 4}},
                {"type": "message_stop"},
            ),
        ])
        result = self.send()
        self.assertEqual(len(self.records), 2)
        replies = self.records[1][-1]["messages"][-1]["content"]
        self.assertEqual([(r["tool_use_id"], r["is_error"]) for r in replies], [("missing", True), ("present", False)])
        self.assertIn("找不到", replies[0]["content"])
        self.assertEqual(replies[1]["content"], "可读内容")
        self.assertFalse(result["is_error"])
        self.assertEqual([f for f in self.events if f["type"] == "result"], [result])
        turn = {"blocks": [], "_mid": "m0", "_seq": 0, "native": "", "_customAPI": True}
        for frame in self.events:
            frames.reduce_frame(turn, frame)
        frames.finish_blocks(turn, True)
        self.assertEqual([(b["body"], b["state"], b["detail"]) for b in turn["blocks"] if b["kind"] == "tool"], [
            ("missing", "error", replies[0]["content"]), ("present", "ok", "可读内容"),
        ])
        # message_delta reports cumulative output for this request, not an increment.
        self.assertEqual((turn["steps"], turn["inputTokens"], turn["outputTokens"],
                          turn["cachedTokens"], turn["writeTokens"]), (2, 24, 9, 15, 3))
        self.assertEqual(self.checkpoint()["answer"], "只读到一份")
        self.assertNotIn(self.key, self.public())

    def test_usage_trailer_is_counted_once_and_not_inherited_on_resume(self):
        usage = {"choices": [], "usage": {
            "prompt_tokens": 19, "completion_tokens": 6, "prompt_cache_hit_tokens": 12,
        }}
        self.replies.extend([
            sse(chunk({"content": "第一轮"}, "stop"), usage, usage, "[DONE]"),
            completion("本轮未报告"),
        ])
        first = self.send()
        self.assertEqual(first["usage"], {
            "input_tokens": 19, "output_tokens": 6, "cache_read_input_tokens": 12, "cache_creation_input_tokens": 0,
        })
        resumed = self.send("继续", native=first["session_id"])
        self.assertEqual(resumed["usage"], {
            "input_tokens": 0, "output_tokens": 0, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0,
        })
        self.assertEqual(self.checkpoint()["answer"], "本轮未报告")
        self.assertEqual([f for f in self.events if f["type"] == "result"], [first, resumed])

    def test_empty_and_quota_responses_have_distinct_public_errors_without_success(self):
        hidden = "private-detail-" + self.key
        cases = [
            ("openai", sse(chunk({"reasoning_content": hidden}, "stop"),
                           {"choices": [], "usage": {"completion_tokens": 5}}, "[DONE]"), "可显示"),
            ("anthropic", {"type": "message", "content": [{"type": "thinking", "thinking": hidden}],
                           "stop_reason": "end_turn"}, "可显示"),
            ("gemini", {"candidates": [{"content": {"parts": [{"thought": True, "text": hidden}]},
                                         "finishReason": "STOP"}]}, "可显示"),
            ("openai", (429, {"error": {"code": "insufficient_quota", "message": hidden}}), "429.*额度"),
        ]
        for protocol, reply, diagnostic in cases:
            with self.subTest(protocol=protocol, diagnostic=diagnostic):
                self.profile["protocol"] = protocol
                self.events.clear()
                self.replies.append(reply)
                before = len(self.records)
                with self.assertRaisesRegex(PublicError, diagnostic) as error:
                    self.send()
                self.assertEqual(len(self.records), before + 1)
                self.assertFalse(any(frame["type"] == "result" for frame in self.events))
                self.assertFalse(list(self.workspace.parent.glob("*.json")))
                self.assertNotIn(self.key, str(error.exception) + self.public())
                self.assertNotIn("private-detail-", str(error.exception) + self.public())

    def test_openai_optional_details_do_not_discard_text_or_valid_cache_alias(self):
        self.profile["protocol"] = "openai"
        for details in ("unknown", [5], {"cached_tokens": "?"}, {"cached_tokens": 3}):
            with self.subTest(details=details):
                self.replies.append(dict(completion("有效回复"), usage={
                    "prompt_tokens_details": details, "prompt_cache_hit_tokens": 5,
                    "completion_tokens": 2,
                }))
                usage = self.send()["usage"]
                self.assertEqual(usage["output_tokens"], 2)
                self.assertEqual(usage["cache_read_input_tokens"], 3 if details == {"cached_tokens": 3} else 5)
                self.assertEqual(self.checkpoint()["answer"], "有效回复")

    def test_invalid_optional_gemini_counter_preserves_reply_and_valid_sibling(self):
        self.profile["protocol"] = "gemini"
        for count in (None, True, -2, "unknown", 2**64):
            with self.subTest(count=count):
                self.replies.append({
                    "candidates": [{"content": {"parts": [{"text": "正常回复"}]}, "finishReason": "STOP"}],
                    "usageMetadata": {"candidatesTokenCount": count, "thoughtsTokenCount": 4},
                })
                self.assertEqual(self.send()["usage"]["output_tokens"], 4)
                self.assertEqual(self.checkpoint()["answer"], "正常回复")


class CustomAPIWireEchoTests(unittest.TestCase):
    def test_escaped_keys_never_reach_tool_handling(self):
        from types import SimpleNamespace
        from custom_api_wire import reply

        def unexpected_ack():
            self.fail("A rejected tool batch must not be acknowledged")

        chat = SimpleNamespace(uid="t", texts={}, usage={}, acknowledge=unexpected_ack)
        for key in ('sample"quote', r"sample\slash", "sample-plain"):
            for field, identifier, name, arguments in (
                ("pattern", "t", "search_files", {"pattern": "prefix-" + key}),
                ("nested", "t", "search_files", {"items": [None, {"text": key}]}),
                ("map key", "t", "search_files", {"items": [{key: False}]}),
                ("id", "id-" + key, "search_files", {}),
                ("name", "t", "fn-" + key, {}),
            ):
                call = dict(id=identifier, function=dict(name=name, arguments=json.dumps(arguments)))
                block = dict(type="tool_use", id=identifier, name=name, input=arguments)
                part = {"functionCall": dict(name=name, id=identifier, args=arguments)}
                for protocol, packet in (
                    ("openai", chunk({"tool_calls": [call]}, "tool_calls")),
                    ("anthropic", dict(type="message", content=[block], stop_reason="tool_use")),
                    ("gemini", {"candidates": [{"content": {"parts": [part]}, "finishReason": "STOP"}]}),
                ):
                    with self.subTest(protocol=protocol, field=field):
                        with self.assertRaisesRegex(PublicError, "密钥") as failure:
                            reply(dict(protocol=protocol, apiKey=key), chat, [packet])
                        self.assertNotIn(key, str(failure.exception))

    def test_json_delimiters_do_not_count_as_echoed_content(self):
        from types import SimpleNamespace
        from custom_api_wire import reply

        chat = SimpleNamespace(uid="t", texts={}, usage={}, acknowledge=lambda: None)
        call = dict(id="one", function=dict(name="search_files", arguments='{"pattern":"中文"}'))
        packet = chunk({"tool_calls": [call]}, "tool_calls")
        result = reply(dict(protocol="openai", apiKey='"'), chat, [packet])
        self.assertEqual(json.loads(result["tool_calls"][0]["function"]["arguments"]), {"pattern": "中文"})


if __name__ == "__main__":
    unittest.main()
