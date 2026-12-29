"""Display blocks from the official Claude Code JSONL stream.

This reducer is checkpointable. We keep visible text, tools and usage. Internal
thinking blocks, raw settings, machine identities and auth frames never enter
the UI history.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
from itertools import groupby
from pathlib import Path
from tempfile import NamedTemporaryFile
from typing import Any

PREVIEW_LENGTH = 4096
_FOLDED = "\n…（已折叠剩余输出）"
_NONSPACE = re.compile(r"\S")
_CREDENTIAL_FIELD = re.compile(
    r"(?:authorization|cookie|api[_-]?key|(?:access|auth|refresh)[_-]?token|\btoken|"
    r"secret(?:[_-]?key)?|password|passwd|密码|口令|密钥|令牌)[\\\"']*\s*[:=：]"
    r"|\bbearer\s+",
    re.I,
)


def _diagnostic(value) -> str:
    """Sanitize a failure before either a private checkpoint or a public event."""
    from context_journal import HIDDEN, redact

    text = str(value)
    # Header values can be short, quoted or multiline. Do not guess where the
    # credential ends. Keep the preceding explanation and the error category.
    marker = _CREDENTIAL_FIELD.search(text)
    if marker:
        text = text[:marker.start()] + HIDDEN
    return redact(text)


def _encoded_image(path: Path, item: dict) -> tuple[str, str]:
    data = path.read_bytes()
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        mime = "image/png"
    elif data.startswith(b"\xff\xd8\xff"):
        mime = "image/jpeg"
    else:
        raise ValueError(f"图片格式不正确，请重新添加 {item['name']}")
    # Release the original bytes before allocating the ASCII string.
    data = base64.b64encode(data)
    return mime, data.decode("ascii")


def _attachment_text(path: Path, item: dict) -> str:
    try:
        body = path.read_text(encoding="utf-8-sig")
    except UnicodeDecodeError as e:
        raise ValueError(
            f"无法将 {item['name']} 作为文本读取。图片请直接粘贴。"
        ) from e
    if "\x00" in body:
        raise ValueError(
            "外部二进制文件不能当作文本附件。请把它放入项目或转成图片。"
        )
    return body


def user_frame(turn: dict) -> dict:
    parts = []
    refs = []
    # Reuse only immutable payloads within this one frame. Keep each occurrence.
    images = {}
    files = {}
    root = None
    for item in turn["attachments"]:
        p = Path(item["path"])
        if item["kind"] == "image":
            if p not in images:
                images[p] = _encoded_image(p, item)
            mime, encoded = images[p]
            parts.append(
                {
                    "type": "image",
                    "source": {
                        "type": "base64",
                        "media_type": mime,
                        "data": encoded,
                    },
                }
            )
            continue
        if refs:
            refs.append("\n\n")
        if item["kind"] == "reference":
            if root is None:
                root = Path(turn["project"]).resolve()
            rel = p.resolve().relative_to(root)
            if not (Path(turn["_base"]) / rel).exists():
                raise ValueError(f"{rel} 不在这次项目快照中，请检查路径和忽略规则。")
            refs.append(f"项目中的文件或文件夹：{rel}")
        elif item["kind"] == "file":
            if p not in files:
                files[p] = _attachment_text(p, item)
            refs.extend((f"附上的文本文件 {item['name']}\n", files[p], "\n（文件结束）"))
        else:
            raise ValueError("无法识别的附件类型")
    if refs:
        parts.append({"type": "text", "text": "".join(refs)})
    if turn.get("_orchestrationVersion"):
        if turn["prompt"]:
            parts.append({"type": "text", "text": turn["prompt"]})
    else:
        parts.append({"type": "text", "text": turn["prompt"].strip() or "请查看我附上的内容。"})
    return {"type": "user", "message": {"role": "user", "content": parts}}


def block(key, kind, body="", name="", state="ok", detail=""):
    return {
        "id": str(key),
        "kind": kind,
        "body": body,
        "name": name,
        "state": state,
        "detail": detail,
    }


def clip(text: str, length=PREVIEW_LENGTH) -> str:
    return text if len(text) <= length else text[:length] + _FOLDED


def _output_preview(raw: str) -> str:
    """Equivalent to clip(raw.strip()) without copying a long output to trim it."""
    if len(raw) <= PREVIEW_LENGTH:
        return raw.strip()
    first = _NONSPACE.search(raw)
    if first is None:
        return ""
    start = first.start()
    end = start + PREVIEW_LENGTH
    if _NONSPACE.search(raw, end):
        return raw[start:end] + _FOLDED
    return raw[start:end].rstrip()


def _save_output(stage: Path, text: str) -> str | None:
    """Commit only displayable tool text. Replayed frames share the same file."""
    directory = stage / "ToolOutput"
    try:
        data = text.encode("utf-8")
        key = hashlib.sha256(data).hexdigest()[:32]
        directory.mkdir(mode=0o700, exist_ok=True)
        if directory.is_symlink():
            return None
        target = directory / (key + ".txt")
        if not target.is_symlink() and target.is_file():
            return key
        path = None
        try:
            with NamedTemporaryFile(dir=directory, prefix=".", delete=False) as temp:
                path = Path(temp.name)
                temp.write(data)
                temp.flush()
                os.fsync(temp.fileno())
            path.replace(target)
        except OSError:
            if path is not None:
                path.unlink(missing_ok=True)
            raise
        return key
    except (OSError, UnicodeError):
        # A local preview cache failure must not interrupt the remote turn.
        return None


def strings(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            str(x.get("text") or "")
            for x in content
            if isinstance(x, dict) and x.get("type") == "text"
        )
    return ""


def tool_summary(name, payload):
    payload = payload if isinstance(payload, dict) else {}
    if name in {"Bash", "mcp__liny__macbook_exec"} and isinstance(
        payload.get("command"), str
    ):
        return payload["command"]
    value = next(
        (
            payload.get(k)
            for k in (
                "file_path",
                "command",
                "pattern",
                "path",
                "query",
                "description",
                "url",
                "notebook_path",
            )
            if isinstance(payload.get(k), str) and payload[k]
        ),
        "",
    )
    if "/workspace/" in value and name != "Bash":
        value = value.split("/workspace/", 1)[1]
    if name == "TodoWrite" and isinstance(payload.get("todos"), list):
        value = " · ".join(
            str(t.get("content", "")) for t in payload["todos"] if isinstance(t, dict)
        )
    return clip(value, 700)


def _command_location(record, payload):
    if (
        record["name"] == "mcp__liny__macbook_exec"
        and isinstance(payload, dict)
        and payload.get("command")
    ):
        record["commandTarget"] = (
            "project" if payload.get("target") == "project" else "snapshot"
        )
        if isinstance(payload.get("cwd"), str):
            record["commandDirectory"] = payload["cwd"]


def put(t, record):
    for i, b in enumerate(t["blocks"]):
        if b["id"] == record["id"]:
            if record["kind"] == "tool" and b["state"] in {"ok", "error"}:
                record.update(detail=b["detail"], state=b["state"])
                if "outputID" in b:
                    record["outputID"] = b["outputID"]
            t["blocks"][i] = record
            return
    t["blocks"].append(record)


def _normal_block(t, b, index, complete, stage):
    kind = b.get("type")
    if kind == "text":
        txt = str(b.get("text") or "")
        key = t["_mid"] + "/" + str(index)
        if not txt and not complete:
            return
        put(t, block(key, "text", txt))
    elif kind in {"tool_use", "server_tool_use"}:
        tag = b.get("id") or (t["_mid"] + "/tool" + str(index))
        name = str(b.get("name", ""))
        record = block(tag, "tool", tool_summary(name, b.get("input")), name, "busy")
        _command_location(record, b.get("input"))
        put(t, record)
    elif kind in {"tool_result", "web_search_tool_result", "web_fetch_tool_result"}:
        for item in reversed(t["blocks"]):
            if item["kind"] == "tool" and item["id"] == b.get("tool_use_id"):
                content = b.get("content")
                web_error = (
                    kind in {"web_search_tool_result", "web_fetch_tool_result"}
                    and isinstance(content, dict)
                    and content.get("type") == kind + "_error"
                )
                failed = web_error or b.get("is_error")
                item["state"] = "error" if failed else "ok"
                # A corrected result can hide its output (e.g. a successful Write).
                # Do not keep an earlier failure's preview or full-output link.
                item["detail"] = ""
                item.pop("outputID", None)
                if web_error:
                    label = "网页搜索失败" if kind == "web_search_tool_result" else "网页读取失败"
                    code = content.get("error_code")
                    if isinstance(code, str) and re.fullmatch(r"[a-z0-9_]{1,80}", code):
                        label += f"（{code}）"
                    item["detail"] = label
                    break
                if item["name"] in {
                    "Bash",
                    "mcp__liny__macbook_exec",
                    "Grep",
                    "Glob",
                    "Read",
                    "WebSearch",
                    "WebFetch",
                } or failed or ((t.get("provider") == "deepseek" or t.get("_customAPI")) and b.get("outputID")):
                    raw = strings(content)
                    saved = b.get("outputID")
                    if failed:
                        clean = _diagnostic(raw)
                        if clean != raw:
                            # The provider's original output could still contain the secret.
                            raw, saved = clean, None
                    item["detail"] = _output_preview(raw)
                    if (
                        (t.get("provider") == "deepseek" or t.get("_customAPI")) and stage is not None
                        and isinstance(saved, str) and re.fullmatch(r"[0-9a-f]{32}", saved)
                        and not (stage / "ToolOutput").is_symlink()
                        and not (stage / "ToolOutput" / (saved + ".txt")).is_symlink()
                        and (stage / "ToolOutput" / (saved + ".txt")).is_file()
                    ):
                        item["outputID"] = saved
                    elif stage is not None and len(raw) > PREVIEW_LENGTH:
                        key = _save_output(stage, raw)
                        if key:
                            item["outputID"] = key
                        elif len(item["detail"]) > PREVIEW_LENGTH:
                            item["detail"] = (
                                item["detail"][:PREVIEW_LENGTH] + "\n…（剩余输出未保存）"
                            )
                break


def _delta_key(frame):
    if not isinstance(frame, dict) or frame.get("type") != "stream_event":
        return None
    event = frame.get("event")
    if not isinstance(event, dict) or event.get("type") != "content_block_delta":
        return None
    delta = event.get("delta")
    if not isinstance(delta, dict):
        return None
    if delta.get("type") == "text_delta":
        field = "text"
    elif delta.get("type") == "input_json_delta":
        field = "partial_json"
    else:
        return None
    if isinstance(delta.get(field), str):
        return str(event.get("index", 0)), field
    return None


def coalesce_deltas(batch: list[dict]):
    """Join adjacent appends only within one already received poll checkpoint."""
    if len(batch) < 2:
        yield from batch
        return
    for key, group in groupby(batch, _delta_key):
        if key is None:
            yield from group
            continue
        first = next(group)
        event = first["event"]
        field = key[1]
        parts = [event["delta"][field]]
        for frame in group:
            parts.append(frame["event"]["delta"][field])
        if len(parts) == 1:
            yield first
        else:
            delta = {**event["delta"], field: "".join(parts)}
            yield {**first, "event": {**event, "delta": delta}}


def _count(value) -> int:
    """Optional counters must not discard a valid final answer or error."""
    try:
        count = int(value)
    except (TypeError, ValueError, OverflowError):
        return 0
    return count if 0 <= count < 2**63 else 0


def reduce_frame(t: dict, frame: dict, stage: Path | None = None):
    """Mutate a turn to reflect exactly one complete frame, never an event fragment."""
    kind = frame.get("type")
    if kind == "control_notice":
        t["controlNotice"] = frame.get("message", "")
        return
    if kind == "consult" and t.get("provider") == "deepseek":
        answer = frame.get("answer", "")
        put(t, block(
            frame["id"], "consult", frame["question"], frame.get("model", ""),
            frame["state"], _diagnostic(answer) if frame["state"] == "error" else answer,
        ))
    elif kind == "steer_ack":
        for b in t["blocks"]:
            if b["kind"] == "steer" and b["id"] == frame.get("id"):
                if frame.get("accepted") is True:
                    b.update(state="sent", detail="")
                elif b["state"] == "pending" and frame.get("accepted") is False:
                    b.update(state="error", detail="智能体没有接收这条引导。")
                break
    elif kind == "system":
        if frame.get("subtype") == "init":
            t["liveModel"] = str(frame.get("model") or "")
            t["_initialized"] = True
            t["native"] = str(frame.get("session_id") or "")
        elif (
            frame.get("subtype") == "deepseek_retry" and t.get("provider") == "deepseek"
            and re.fullmatch(r"deepseek-[0-9]+", str(frame.get("session_id", "")))
        ):
            retry_id = frame["session_id"] + "/0"
            t["blocks"] = [
                b for b in t["blocks"] if not (b["kind"] == "text" and b["id"] == retry_id)
            ]
        elif frame.get("subtype") == "compact_boundary":
            put(
                t,
                block("compact" + str(len(t["blocks"])), "note", "Claude 已整理上下文"),
            )
    elif kind == "stream_event":
        event = frame.get("event") or {}
        what = event.get("type")
        idx = event.get("index", 0)
        if what == "message_start":
            t["_closedText"] = []
            t["_toolChunks"] = {}
            t["_seq"] += 1
            t["_mid"] = (event.get("message") or {}).get("id") or "m" + str(t["_seq"])
        elif what == "content_block_start":
            b = event.get("content_block") or {}
            if b.get("type") in {"tool_use", "server_tool_use"}:
                t.setdefault("_toolChunks", {})[str(idx)] = {
                    "id": b.get("id"),
                    "value": "",
                }
            _normal_block(t, b, idx, False, stage)
        elif what == "content_block_stop":
            t.setdefault("_closedText", []).append(t["_mid"] + "/" + str(idx))
            partial = t.get("_toolChunks", {}).pop(str(idx), None)
            if partial and partial["value"]:
                try:
                    payload = json.loads(partial["value"])
                    for item in reversed(t["blocks"]):
                        if item["id"] == partial["id"] and item["kind"] == "tool":
                            item["body"] = (
                                tool_summary(item["name"], payload) or item["body"]
                            )
                            _command_location(item, payload)
                            break
                except (TypeError, ValueError):
                    pass
        elif what == "content_block_delta":
            delta = event.get("delta") or {}
            if delta.get("type") == "input_json_delta":
                chunk = t.get("_toolChunks", {}).get(str(idx))
                if chunk:
                    chunk["value"] += str(delta.get("partial_json") or "")
            if delta.get("type") == "text_delta":
                key = t["_mid"] + "/" + str(idx)
                value = str(delta.get("text") or "")
                if t["blocks"] and t["blocks"][-1]["id"] == key:
                    t["blocks"][-1]["body"] += value
                else:
                    # A user can steer while this same text block is streaming.
                    current = next((b for b in reversed(t["blocks"]) if b["id"] == key), None)
                    if current is None:
                        t["blocks"].append(block(key, "text", value))
                    else:
                        current["body"] += value
    elif kind in {"assistant", "user"}:
        message = frame.get("message") or {}
        mid = message.get("id")
        if kind == "assistant" and mid and mid != t["_mid"]:
            t["_mid"] = mid
            t["_nextidx"] = 0
        if (
            kind == "assistant"
            and message.get("model")
            and message.get("model") != "<synthetic>"
        ):
            t["liveModel"] = str(message["model"])
        if frame.get("error"):
            t["_remoteError"] = _diagnostic(frame["error"])
        content = message.get("content")
        if not isinstance(content, list):
            return
        # Some versions wrap each completed block in a separate assistant frame.
        for i, b in enumerate(content):
            if not isinstance(b, dict):
                continue
            if kind == "user" and b.get("type") not in {
                "tool_result",
                "web_search_tool_result",
                "web_fetch_tool_result",
            }:
                continue
            if b.get("type") == "text":
                body = b.get("text") or ""
                shown = _diagnostic(body) if frame.get("error") else body
                normalized = body.strip()
                visible = [
                    x
                    for x in t["blocks"]
                    if x["kind"] == "text" and x["id"].startswith(t["_mid"] + "/")
                ]
                existing = next(
                    (x for x in visible if x["body"].strip() == normalized), None
                )
                if not existing:
                    existing = next(
                        (
                            x
                            for x in reversed(visible)
                            if x["id"] not in t.get("_closedText", [])
                            and x["body"]
                            and body.startswith(x["body"])
                        ),
                        None,
                    )
                if existing:
                    existing["body"] = shown
                    continue
                # Completed messages without partials must be rendered too.
                if not normalized:
                    continue
                put(
                    t,
                    block(
                        str(frame.get("uuid") or (t["_mid"] + "-final")) + "/" + str(i),
                        "text",
                        shown,
                    ),
                )
            else:
                _normal_block(t, b, i, True, stage)
    elif kind == "result":
        t["_result"] = True
        if not frame.get("queued_turn_count"):
            t["_inputClosed"] = True
        t["native"] = str(frame.get("session_id") or t["native"])
        failed = frame.get("is_error") or frame.get("subtype", "success") != "success"
        if failed:
            errors = frame.get("errors") or []
            if not isinstance(errors, list):
                errors = [errors]
            t["_remoteError"] = clip(
                _diagnostic(
                    frame.get("result")
                    or "; ".join(str(x) for x in errors)
                    or t.get("_remoteError")
                    or frame.get("subtype", "执行出错")
                ),
                1600,
            )
        else:
            answer = str(frame.get("result") or "").strip()
            if answer and not any(
                x["kind"] == "text" and x["body"].strip() == answer for x in t["blocks"]
            ):
                previous = "\n".join(
                    x["body"] for x in t["blocks"] if x["kind"] == "text"
                ).strip()
                if answer != previous:
                    key = "answer" if not any(b["id"] == "answer" for b in t["blocks"]) else f"answer-{len(t['blocks'])}"
                    put(t, block(key, "text", answer))
        usage = frame.get("usage")
        if not isinstance(usage, dict):
            usage = {}
        t["inputTokens"] = _count(usage.get("input_tokens"))
        t["outputTokens"] = _count(usage.get("output_tokens"))
        t["cachedTokens"] = _count(usage.get("cache_read_input_tokens"))
        t["writeTokens"] = _count(usage.get("cache_creation_input_tokens"))
        t["duration"] = _count(frame.get("duration_ms"))
        t["steps"] = _count(frame.get("num_turns"))
        if t["native"] and not failed:
            t["_initialized"] = True


def finish_blocks(t, ok):
    t.pop("_toolChunks", None)
    for item in t["blocks"]:
        if item["state"] == "busy":
            item["state"] = "ok" if ok else "stopped"
    t["blocks"] = [b for b in t["blocks"] if b["kind"] != "text" or b["body"].strip()]


def reason(code, raw=""):
    errors = {
        "session_missing": "找不到 Claude 主机上的原生会话。请从本条消息开启新对话。",
        "session_exists": "Claude 主机上已有同名会话，当前任务没有重发。",
        "session_busy": "Claude 主机上的同一会话还有任务未结束，请稍后重试。",
        "session_mismatch": "远端会话编号与本轮不一致，尚未写回。",
        "model_auth_error": "请检查 Claude 主机桌面中的 Claude 登录状态。",
        "model_unavailable": "当前模型不可用，可以改用默认模型。",
        "permission_denied": "Claude Code 未获得执行权限。",
        "mcp_unavailable": "Claude 主机未连上本轮电脑工具，请检查 SSH 转发。",
        "mcp_path": "Claude 主机无法创建本轮电脑工具的连接目录。",
        "workspace_error": "无法在 Claude 主机上准备项目副本。",
        "cli_flags": "当前 Claude Code 版本与启动参数不匹配。",
        "no_gui": "Claude 主机当前没有已登录的桌面用户。",
        "no_login": "请在 Claude 主机桌面里的 Claude Code 登录官方订阅。",
        "key_auth": "Claude Code 正在使用 API 密钥，请切换到官方订阅账号。",
        "auth_unavailable": "Claude Code 暂时无法确认登录状态。",
        "wrong_auth": "Claude 主机上需要使用 Claude 账号登录。",
        "wrong_provider": "Claude 主机当前未使用 Claude 官方服务。",
        "wrong_plan": "没有检测到 Claude 主机的 Claude 官方订阅。",
        "bootstrap_error": "无法在 Claude 主机桌面启动工作进程。",
        "missing_cli": "在 Claude 主机上找不到 Claude Code。",
        "interrupted": "Claude 主机上的进程已中断。已保留对话记录。",
        "missing": "找不到原任务，未自动重发。可以新建一轮继续。",
        "usage_limit": "Claude 的订阅用量已达上限。",
        "cli_error": "Claude Code 未能完成任务。",
        "model_error": "Claude 没有返回正常结果。",
        "network_error": "Claude 主机连接 Claude 服务时出错。",
        "invalid_response": "Claude Code 未返回完整结果。",
        "cancelled": "本轮已停止。",
    }
    if "no conversation found" in raw.lower():
        return "Claude Code 的原会话记录已失效。请从这条消息开始新对话。"
    msg = errors.get(code, "Claude Code 执行失败（" + code + "）")
    # Resumed jobs may have an unsanitized diagnostic from an older version.
    return _diagnostic(msg + (" " + raw if raw and raw != code else ""))
