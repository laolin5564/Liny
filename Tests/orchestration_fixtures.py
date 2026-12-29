"""Independent E2E regression fixtures for Liny orchestration (A1-A5).

Uses temporary projects, an independent fake runner, and the real Engine
scheduler/state modules (engine, frames, questions, answer_queue,
team_proposal, subagents, swarm, crew_mail, model_fallback, goals,
history_store, project_memory, session_refs).

Records exact wire boundaries in the shared version=1 layered schema
(user, runtime, context, capabilities), along with byte/char breakdowns,
marker leakage counters, call counts, and optional token/cache metrics.
"""

from __future__ import annotations

import copy
import functools
import hashlib
import json
import os
import re
import sys
import threading
import unittest
import uuid
from collections import defaultdict, deque
from contextlib import ExitStack
from copy import deepcopy
from dataclasses import dataclass, field
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Any, Callable
from unittest.mock import patch

BACKEND_DIR = Path(__file__).resolve().parents[1] / "Backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import engine
import provider_registry as providers

EXECUTION_REQUEST_VERSION = 1

CONTROL_ACTIONS = (
    "ask_user",
    "propose_team",
    "submit_plan",
    "send_message",
    "get_workspace",
    "get_context",
    "get_workflow",
    "task_status",
)

CONTROL_STATUSES = ("ok", "waiting", "error", "cancelled", "duplicate")

ALL_BUILTIN_PROVIDERS = ["claude", "codex", "agy", "grok", "deepseek"]

# Minimal valid 1x1 transparent PNG (67 bytes), zero real user assets.
TINY_PNG = (
    b"\x89PNG\r\n\x1a\n"
    b"\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89"
    b"\x00\x00\x00\x0cIDATx\x9cc`\x00\x00\x00\x02\x00\x01H\xaf\xa4q"
    b"\x00\x00\x00\x00IEND\xaeB`\x82"
)

_FORBIDDEN_SECRET_KEYS = frozenset(
    {
        "apikey",
        "api_key",
        "authorization",
        "token",
        "access_token",
        "refresh_token",
        "secret",
        "password",
        "cookie",
        "deepseekkey",
    }
)

_MARKER_PATTERNS: dict[str, re.Pattern[str]] = {
    "LINY_QUESTION": re.compile(r"\bLINY_QUESTION\b"),
    "LINY_TEAM": re.compile(r"\bLINY_TEAM\b"),
    "LINY_MESSAGE": re.compile(r"\bLINY_MESSAGE\b"),
    "prd_todo_template": re.compile(
        r"把两份 Markdown 写入项目的 docs 目录|\"docs\":\[\"PRD 的相对路径\""
    ),
    "mcp_cli_command": re.compile(
        r"--mcp-client|\bcall 工具名\b|/tmp/ly-[a-zA-Z0-9_-]+"
    ),
    "workspace_prefix": re.compile(r"当前目录是 Liny 的本轮"),
    "role_worker_prefix": re.compile(r"\brole=worker\b"),
}

_INSTRUCTION_SNIPPETS = (
    "当前目录是 Liny 的本轮",
    "role=worker",
    "LINY_QUESTION",
    "LINY_TEAM",
    "你是本次对话的主持人",
    "这是一次方案竞赛",
    "你是本轮受邀的子 Agent",
    "现在只制定工作分工",
    "本轮 Liny MCP 连接用户的 Mac",
    "模型降级",
    "上一模型",
)

_CONTEXT_SNIPPETS = (
    "项目中的文件或文件夹：",
    "附上的文本文件 ",
    "以下是本对话中先前的问答",
    "项目记忆",
    "引用会话",
    "其他成员",
    "成员回报",
    "持续目标",
)


class ContractGapError(AssertionError):
    """Raised ONLY when a known pre-O12 contract assertion fails on legacy code."""


class FixtureFaultError(RuntimeError):
    """Raised when the test harness itself encounters an unexpected malfunction."""


def pending_o12(requirement: str, reason: str) -> Callable:
    """Mark a target post-O12 assertion as expectedFailure ONLY for ContractGapError.

    Any fixture error (RuntimeError, KeyError, TypeError, AttributeError, or plain
    AssertionError from harness invariants) is never masked and fails the suite.
    Set LINY_E2E_STRICT=1 to run all target assertions strictly during O12/O13.
    """
    strict = os.environ.get("LINY_E2E_STRICT") == "1"

    def decorator(fn: Callable) -> Callable:
        @functools.wraps(fn)
        def wrapped(self, *args, **kwargs):
            try:
                return fn(self, *args, **kwargs)
            except ContractGapError:
                raise
            except BaseException:
                outcome = getattr(self, "_outcome", None)
                if outcome is not None:
                    outcome.expecting_failure = False
                raise

        wrapped.__unittest_expecting_failure__ = not strict
        wrapped._pending_o12 = (requirement, reason)
        return wrapped

    return decorator


def uid() -> str:
    return uuid.uuid4().hex


def utf8_bytes(value: Any) -> int:
    if value is None:
        return 0
    if isinstance(value, str):
        return len(value.encode("utf-8"))
    return len(
        json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    )


def init_frame(sid: str, model: str = "sim-model") -> dict:
    return {
        "type": "system",
        "subtype": "init",
        "session_id": str(uuid.UUID(hex=sid)),
        "model": model,
    }


def result_frame(
    sid: str,
    text: str = "已完成",
    *,
    usage: dict | None = None,
    duration_ms: int = 42,
    num_turns: int = 1,
    is_error: bool = False,
    subtype: str = "success",
    queued_turn_count: int = 0,
) -> dict:
    frame = {
        "type": "result",
        "subtype": subtype,
        "session_id": str(uuid.UUID(hex=sid)),
        "is_error": is_error,
        "result": text,
        "duration_ms": duration_ms,
        "num_turns": num_turns,
    }
    if usage is not None:
        frame["usage"] = dict(usage)
    if queued_turn_count:
        frame["queued_turn_count"] = queued_turn_count
    return frame


def stream_event(kind: str, **fields) -> dict:
    return {"type": "stream_event", "event": {"type": kind, **fields}}


def steer_ack_frame(mid: str, accepted: bool = True) -> dict:
    return {"type": "steer_ack", "id": mid, "accepted": accepted}


def text_delta_frames(text: str, mid: str = "m1", index: int = 0) -> list[dict]:
    return [
        stream_event(
            "message_start",
            message={"id": mid, "role": "assistant", "content": []},
        ),
        stream_event(
            "content_block_delta",
            index=index,
            delta={"type": "text_delta", "text": text},
        ),
        stream_event("content_block_stop", index=index),
    ]


def _check_no_secret_keys(obj: Any, path: str = "") -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(k, str) and k.lower() in _FORBIDDEN_SECRET_KEYS:
                raise ValueError(f"执行请求禁止包含凭据字段: {path or k}")
            _check_no_secret_keys(v, f"{path}.{k}" if path else str(k))
    elif isinstance(obj, list):
        for i, item in enumerate(obj):
            _check_no_secret_keys(item, f"{path}[{i}]")


def build_request(
    *,
    user: dict,
    runtime: dict,
    context: list[dict],
    capabilities: dict,
) -> dict:
    """Shared version=1 layered execution request builder (O01a/O11a contract)."""
    if not isinstance(user, dict) or not isinstance(user.get("text"), str):
        raise ValueError("user 必须包含字符串字段 text")
    attachments = user.get("attachments", [])
    if not isinstance(attachments, list):
        raise ValueError("user.attachments 必须是列表")
    if not isinstance(runtime, dict):
        raise ValueError("runtime 必须是字典")
    if not isinstance(context, list):
        raise ValueError("context 必须是带 source/kind/data 的数组")
    normalized_context = []
    for idx, item in enumerate(context):
        if (
            not isinstance(item, dict)
            or not isinstance(item.get("source"), str)
            or not item["source"]
            or not isinstance(item.get("kind"), str)
            or not item["kind"]
            or "data" not in item
        ):
            raise ValueError(f"context[{idx}] 必须包含 source、kind 和 data")
        normalized_context.append(
            {
                "source": item["source"],
                "kind": item["kind"],
                "data": deepcopy(item["data"]),
            }
        )
    if not isinstance(capabilities, dict):
        raise ValueError("capabilities 必须是字典")
    payload = {
        "version": EXECUTION_REQUEST_VERSION,
        "user": {
            "text": user["text"],
            "attachments": deepcopy(attachments),
        },
        "runtime": deepcopy(runtime),
        "context": normalized_context,
        "capabilities": deepcopy(capabilities),
    }
    _check_no_secret_keys(payload)
    return payload


def provider_capabilities(provider: str, mode: str) -> dict:
    """Derive a clean capabilities snapshot from provider_registry."""
    try:
        adapter = providers.get(provider)
    except ValueError:
        return {
            "provider": provider,
            "mode": mode,
            "separate_instructions": False,
            "native_questions": False,
            "internal_tools": False,
            "structured_task_channel": False,
            "attachments": False,
            "images": False,
            "resume": False,
            "steering": False,
            "tools": False,
            "mcp": False,
        }
    return {
        "provider": adapter.id,
        "mode": mode,
        "transport": adapter.transport,
        "separate_instructions": adapter.id in ("claude", "codex", "deepseek") or adapter.custom,
        "native_questions": adapter.id == "codex",
        "internal_tools": bool(adapter.tools),
        "structured_task_channel": bool(adapter.tools or adapter.mcp),
        "attachments": True,
        "images": bool(adapter.images),
        "resume": bool(adapter.resume),
        "steering": bool(adapter.steering),
        "tools": bool(adapter.tools),
        "mcp": bool(providers.supports_mcp(adapter.id, mode)),
    }


def _classify_legacy_part(part_text: str) -> tuple[str, str]:
    """Return (bucket, kind) where bucket is 'instruction' or 'context'."""
    for snippet in _CONTEXT_SNIPPETS:
        if snippet in part_text:
            return "context", "legacy_injected_context"
    for snippet in _INSTRUCTION_SNIPPETS:
        if snippet in part_text:
            return "instruction", "legacy_injected_instruction"
    return "context", "legacy_prefixed_block"


def _scan_leaked_markers(texts: list[str]) -> dict[str, int]:
    joined = "\n".join(texts)
    return {
        name: len(pattern.findall(joined))
        for name, pattern in _MARKER_PATTERNS.items()
    }


def _detect_layered_request(message: Any, options: dict) -> dict | None:
    if isinstance(message, dict) and message.get("version") == EXECUTION_REQUEST_VERSION:
        if all(k in message for k in ("user", "runtime", "context", "capabilities")):
            return message
    if isinstance(options, dict):
        for key in ("executionRequest", "execution_request", "request"):
            cand = options.get(key)
            if (
                isinstance(cand, dict)
                and cand.get("version") == EXECUTION_REQUEST_VERSION
                and all(k in cand for k in ("user", "runtime", "context", "capabilities"))
            ):
                return cand
    return None


@dataclass
class BoundaryRecord:
    kind: str  # "dispatch" | "steer"
    call_index: int
    jid: str
    sid: str
    mid: str
    provider: str
    mode: str
    role: str
    protocol_version: int
    layered: dict
    raw_message: dict
    raw_options: dict
    had_private_profile: bool
    private_keys: list[str]
    expected_user_text: str
    wire_text_parts: list[str]
    wire_image_count: int
    user_text_verbatim: str
    user_text_bytes: int
    user_text_chars: int
    wire_user_total_bytes: int
    wire_user_total_chars: int
    injected_prefix_bytes: int
    injected_prefix_chars: int
    instruction_bytes: int
    context_items: list[dict]
    context_bytes: int
    tool_declarations: list[dict]
    tool_declaration_bytes: int
    leaked_markers: dict[str, int]
    usage: dict[str, int | None] = field(
        default_factory=lambda: {
            "input_tokens": None,
            "output_tokens": None,
            "cached_tokens": None,
            "write_tokens": None,
        }
    )

    def to_metrics_dict(self) -> dict:
        return {
            "kind": self.kind,
            "call_index": self.call_index,
            "jid": self.jid,
            "sid": self.sid,
            "mid": self.mid,
            "provider": self.provider,
            "mode": self.mode,
            "role": self.role,
            "protocol_version": self.protocol_version,
            "user_text_bytes": self.user_text_bytes,
            "user_text_chars": self.user_text_chars,
            "wire_user_total_bytes": self.wire_user_total_bytes,
            "wire_user_total_chars": self.wire_user_total_chars,
            "injected_prefix_bytes": self.injected_prefix_bytes,
            "injected_prefix_chars": self.injected_prefix_chars,
            "instruction_bytes": self.instruction_bytes,
            "context_count": len(self.context_items),
            "context_bytes": self.context_bytes,
            "tool_declaration_count": len(self.tool_declarations),
            "tool_declaration_bytes": self.tool_declaration_bytes,
            "wire_image_count": self.wire_image_count,
            "leaked_markers": dict(self.leaked_markers),
            "usage": dict(self.usage),
        }


def inspect_wire_payload(
    *,
    kind: str,
    call_index: int,
    jid: str,
    sid: str,
    mid: str,
    message: dict,
    options: dict,
    had_private_profile: bool,
    private_keys: list[str],
    expected_user_text: str,
    role: str,
    declared_tools: list[dict] | None = None,
) -> BoundaryRecord:
    provider = str(options.get("provider") or "claude")
    mode = str(options.get("mode") or "edit")
    tools = list(declared_tools or [])

    layered_direct = _detect_layered_request(message, options)
    if layered_direct is not None:
        user_obj = layered_direct["user"]
        user_text = str(user_obj.get("text") or "")
        attachments = list(user_obj.get("attachments") or [])
        wire_texts = [user_text] if user_text else []
        wire_images = sum(
            1 for a in attachments if isinstance(a, dict) and a.get("kind") == "image"
        )
        runtime_obj = layered_direct["runtime"]
        inst = runtime_obj.get("instructions") or runtime_obj.get("developerInstructions") or ""
        context_list = list(layered_direct["context"])
        caps = dict(layered_direct["capabilities"])
        if not tools and isinstance(runtime_obj.get("tools"), list):
            tools = list(runtime_obj["tools"])
        if not tools and caps.get("internal_tools") and kind == "dispatch" and provider in {"codex", "agy", "grok"}:
            import mcp_hub
            tools, _ = mcp_hub.internal_tools({"role": runtime_obj["role"]},
                                              {"mode": mode, "capabilities": caps})
        expected = expected_user_text if expected_user_text != "" else user_text
        injected_bytes = max(0, utf8_bytes(user_text) - utf8_bytes(expected))
        injected_chars = max(0, len(user_text) - len(expected))
        return BoundaryRecord(
            kind=kind,
            call_index=call_index,
            jid=jid,
            sid=sid,
            mid=mid,
            provider=provider,
            mode=mode,
            role=role,
            protocol_version=EXECUTION_REQUEST_VERSION,
            layered=deepcopy(layered_direct),
            raw_message=deepcopy(message),
            raw_options=deepcopy(options),
            had_private_profile=had_private_profile,
            private_keys=list(private_keys),
            expected_user_text=expected,
            wire_text_parts=wire_texts,
            wire_image_count=wire_images,
            user_text_verbatim=user_text,
            user_text_bytes=utf8_bytes(expected),
            user_text_chars=len(expected),
            wire_user_total_bytes=utf8_bytes(user_text),
            wire_user_total_chars=len(user_text),
            injected_prefix_bytes=injected_bytes,
            injected_prefix_chars=injected_chars,
            instruction_bytes=utf8_bytes(inst),
            context_items=[
                {
                    "source": item.get("source", ""),
                    "kind": item.get("kind", ""),
                    "bytes": utf8_bytes(item.get("data")),
                }
                for item in context_list
            ],
            context_bytes=sum(utf8_bytes(item.get("data")) for item in context_list),
            tool_declarations=deepcopy(tools),
            tool_declaration_bytes=utf8_bytes(tools) if tools else 0,
            leaked_markers=_scan_leaked_markers(wire_texts),
        )

    # Legacy stream-json user_frame decomposition.
    content = ((message or {}).get("message") or {}).get("content") or []
    wire_texts = [
        str(part.get("text") or "")
        for part in content
        if isinstance(part, dict) and part.get("type") == "text"
    ]
    wire_images = sum(
        1 for part in content if isinstance(part, dict) and part.get("type") == "image"
    )
    user_part = wire_texts[-1] if wire_texts else ""
    prefix_parts = wire_texts[:-1] if len(wire_texts) > 1 else []
    expected = expected_user_text if expected_user_text != "" else user_part

    instruction_parts: list[str] = []
    context_entries: list[dict] = []
    for idx, part in enumerate(prefix_parts):
        bucket, item_kind = _classify_legacy_part(part)
        if bucket == "instruction":
            instruction_parts.append(part)
        else:
            context_entries.append(
                {
                    "source": f"legacy.user_frame[{idx}]",
                    "kind": item_kind,
                    "data": part,
                }
            )

    # Total user channel payload on the wire (all text blocks packed into role=user).
    joined_wire_user = "\n\n".join(wire_texts)
    wire_total_bytes = sum(utf8_bytes(t) for t in wire_texts)
    wire_total_chars = sum(len(t) for t in wire_texts)
    expected_bytes = utf8_bytes(expected)
    expected_chars = len(expected)

    if wire_texts and wire_texts[-1] == expected:
        injected_bytes = sum(utf8_bytes(t) for t in prefix_parts)
        injected_chars = sum(len(t) for t in prefix_parts)
    else:
        injected_bytes = max(0, wire_total_bytes - expected_bytes)
        injected_chars = max(0, wire_total_chars - expected_chars)

    attachments_summary = [
        {"kind": "image", "media_type": part.get("source", {}).get("media_type", "")}
        for part in content
        if isinstance(part, dict) and part.get("type") == "image"
    ]
    layered = build_request(
        user={"text": user_part, "attachments": attachments_summary},
        runtime={
            "provider": provider,
            "mode": mode,
            "model": str(options.get("model") or ""),
            "effort": str(options.get("effort") or ""),
            "role": role,
            "resume": bool(options.get("resume", False)),
            "native": str(options.get("native") or ""),
            "steer": bool(options.get("steer", False)),
            "mcp": bool(options.get("mcp", False)),
            "instructions": "\n\n".join(instruction_parts),
        },
        context=context_entries,
        capabilities=provider_capabilities(provider, mode),
    )

    return BoundaryRecord(
        kind=kind,
        call_index=call_index,
        jid=jid,
        sid=sid,
        mid=mid,
        provider=provider,
        mode=mode,
        role=role,
        protocol_version=0,
        layered=layered,
        raw_message=deepcopy(message),
        raw_options=deepcopy(options),
        had_private_profile=had_private_profile,
        private_keys=list(private_keys),
        expected_user_text=expected,
        wire_text_parts=wire_texts,
        wire_image_count=wire_images,
        user_text_verbatim=joined_wire_user,
        user_text_bytes=expected_bytes,
        user_text_chars=expected_chars,
        wire_user_total_bytes=wire_total_bytes,
        wire_user_total_chars=wire_total_chars,
        injected_prefix_bytes=injected_bytes,
        injected_prefix_chars=injected_chars,
        instruction_bytes=sum(utf8_bytes(t) for t in instruction_parts),
        context_items=[
            {
                "source": item["source"],
                "kind": item["kind"],
                "bytes": utf8_bytes(item["data"]),
            }
            for item in context_entries
        ],
        context_bytes=sum(utf8_bytes(item["data"]) for item in context_entries),
        tool_declarations=deepcopy(tools),
        tool_declaration_bytes=utf8_bytes(tools) if tools else 0,
        leaked_markers=_scan_leaked_markers(wire_texts),
    )


class FakeControlBroker:
    """In-memory implementation of the shared handle(action, args, binding) contract.

    Used to verify version=1 control envelope idempotency, argument-conflict
    rejection, role gating, and receipt shape ahead of O01a/O03a/O12 integration.
    """

    _ROLE_ALLOWED = {
        "host": set(CONTROL_ACTIONS),
        "planner": {"submit_plan", "get_workspace", "get_context", "get_workflow", "task_status"},
        "member": {"send_message", "get_workspace", "get_context", "get_workflow", "task_status"},
        "solo": {"ask_user", "propose_team", "get_workspace", "get_context", "get_workflow", "task_status"},
    }

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._receipts: dict[str, tuple[str, dict]] = {}
        self.calls: list[dict] = []

    def handle(self, action: str, args: dict, binding: dict) -> dict:
        required_binding = ("project_id", "session_id", "task_id", "attempt_id", "call_id", "role")
        if not isinstance(binding, dict) or any(
            not isinstance(binding.get(k), str) or not binding[k] for k in required_binding
        ):
            return {
                "status": "error",
                "call_id": str((binding or {}).get("call_id") or ""),
                "result": None,
                "error": "缺少引擎绑定的调用身份字段",
            }
        call_id = binding["call_id"]
        role = binding["role"]
        if action not in CONTROL_ACTIONS:
            return {
                "status": "error",
                "call_id": call_id,
                "result": None,
                "error": f"未知控制动作: {action}",
            }
        if not isinstance(args, dict):
            return {
                "status": "error",
                "call_id": call_id,
                "result": None,
                "error": "控制参数必须为字典",
            }
        allowed = self._ROLE_ALLOWED.get(role, set())
        if action not in allowed:
            return {
                "status": "error",
                "call_id": call_id,
                "result": None,
                "error": f"角色 {role} 无权调用 {action}",
            }
        fingerprint = hashlib.sha256(
            json.dumps(
                {"action": action, "args": args, "task_id": binding["task_id"]},
                ensure_ascii=False,
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()
        with self._lock:
            if call_id in self._receipts:
                prev_fp, prev_receipt = self._receipts[call_id]
                if prev_fp != fingerprint:
                    return {
                        "status": "error",
                        "call_id": call_id,
                        "result": None,
                        "error": "相同 call_id 不能更换调用参数",
                    }
                return {
                    **deepcopy(prev_receipt),
                    "status": "duplicate",
                }
            status = "waiting" if action == "ask_user" else "ok"
            receipt = {
                "status": status,
                "call_id": call_id,
                "result": {"action": action, "accepted": True, "binding": dict(binding)},
                "error": None,
            }
            self._receipts[call_id] = (fingerprint, deepcopy(receipt))
            self.calls.append({"action": action, "args": deepcopy(args), "binding": dict(binding)})
            return receipt


class FakeOrchestrationRunner:
    """Independent fake runner implementing both Transport and LocalRunner boundaries.

    Preserves dispatch(jid, sid, base, message, options, **private) and never
    replaces the real Engine/subagents/swarm/questions/proposal/fallback logic.
    """

    class Offline(Exception):
        pass

    def __init__(self) -> None:
        self.lock = threading.RLock()
        self.target = ""
        self.profiles: dict[str, dict] = {}
        self.deepseek_key = ""

        self.jobs: dict[str, dict] = {}
        self.records: list[BoundaryRecord] = []
        self.records_by_jid: dict[str, list[BoundaryRecord]] = defaultdict(list)
        self.steer_records_by_jid: dict[str, list[BoundaryRecord]] = defaultdict(list)
        self.expected_prompts: dict[str, str] = {}
        self.declared_tools_by_provider: dict[str, list[dict]] = {}

        self.call_counts: dict[str, int] = defaultdict(int)
        self.attempts: list[str] = []
        self.polls: dict[str, list[int]] = defaultdict(list)
        self.downloads: list[str] = []
        self.cancellations: list[str] = []
        self.cleanups: list[str] = []
        self.answers: list[tuple[str, str, str]] = []

        self.frames: dict[str, deque] = defaultdict(deque)
        self.edits: dict[str, dict[str, bytes | None]] = defaultdict(dict)
        self.edits_by_tag: dict[str, dict[str, bytes | None]] = {}
        self.fail_ack: set[str] = set()
        self.hold_upload: set[str] = set()
        self.upload_started = threading.Event()
        self.stop_upload = threading.Event()

        self.blocked_jids: set[str] = set()
        self.blocked_tags: set[str] = set()
        self.blocked_providers: set[str] = set()
        self.waiting = threading.Event()
        self.dispatch_gates: dict[str, threading.Event] = {}
        self.on_dispatch: Callable[[dict, BoundaryRecord], None] | None = None

        self.cancelled: set[str] = set()
        self.completed_or_failed_jids: set[str] = set()
        self.fail_status_by_jid: dict[str, str] = {}
        self.fail_status_by_provider: dict[str, deque[str]] = defaultdict(deque)
        self.fail_frame_by_provider: dict[str, deque[tuple[str, dict]]] = defaultdict(deque)

        self.replies_by_jid: dict[str, str] = {}
        self.replies_by_sid: dict[str, deque[str]] = defaultdict(deque)
        self.replies_by_tag: dict[str, deque[str]] = defaultdict(deque)
        self.plan_reply: str = '[{"index":0,"assignment":"检查样例"}]'
        self.default_reply: str = "已完成"
        self.reply_handler: Callable[[dict, BoundaryRecord], str | None] | None = None

        self.usage_by_jid: dict[str, dict | None] = {}
        self.default_usage: dict | None = {
            "input_tokens": 120,
            "output_tokens": 35,
            "cache_read_input_tokens": 40,
            "cache_creation_input_tokens": 10,
        }

        # Steering simulation state
        self.steer_receipts: dict[str, tuple[str, dict]] = {}
        self.steer_calls: list[str] = []
        self.steer_reject: set[str] = set()
        self.steer_deferred: set[str] = set()
        self.steer_disconnect: set[str] = set()
        self.duplicate_steer_acks: set[str] = set()
        self.steer_received: dict[str, threading.Event] = defaultdict(threading.Event)

        self.completed_tags: list[str] = []

    def for_target(self, target: str | None):
        self.target = "" if target in (None, "") else str(target)
        return self

    def _classify_role(self, message: dict, options: dict) -> str:
        if req := options.get("request"):
            actor = req["runtime"]["role"]
            return "member" if actor == "worker" else actor
        content = ((message or {}).get("message") or {}).get("content") or []
        joined = "\n".join(
            str(p.get("text") or "")
            for p in content
            if isinstance(p, dict) and p.get("type") == "text"
        )
        if "现在只制定工作分工" in joined:
            return "planner"
        if "你是本轮受邀的子 Agent" in joined:
            return "member"
        if options.get("consult"):
            return "member"
        return "host"

    def dispatch(self, jid: str, sid: str, base: Path, message: dict, options: dict, **private) -> str:
        with self.lock:
            self.call_counts["dispatch"] += 1
            call_index = self.call_counts["dispatch"]
            self.attempts.append(jid)
            role = self._classify_role(message, options)
            provider = str(options.get("provider") or "claude")
            expected = self.expected_prompts.get(jid, "")
            declared_tools = self.declared_tools_by_provider.get(provider, [])
            record = inspect_wire_payload(
                kind="dispatch",
                call_index=call_index,
                jid=jid,
                sid=sid,
                mid="",
                message=message,
                options=options,
                had_private_profile="profile" in private,
                private_keys=sorted(private.keys()),
                expected_user_text=expected,
                role=role,
                declared_tools=declared_tools,
            )
            snapshot = {
                str(p.relative_to(base)): p.read_bytes()
                for p in base.rglob("*")
                if p.is_file()
            }
            info = {
                "jid": jid,
                "sid": sid,
                "provider": provider,
                "tag": provider if role == "member" else role,
                "role": role,
                "message": deepcopy(message),
                "options": deepcopy(options),
                "files": snapshot,
                "had_private_profile": "profile" in private,
            }
            if jid in self.jobs and jid not in self.completed_or_failed_jids:
                prev = self.jobs[jid]
                if (
                    prev["sid"] != info["sid"]
                    or prev["message"] != info["message"]
                    or prev["options"] != info["options"]
                ):
                    raise FixtureFaultError(f"retry changed job payload for {jid}")
            else:
                self.completed_or_failed_jids.discard(jid)
                self.jobs[jid] = info
            self.records.append(record)
            self.records_by_jid[jid].append(record)
            if info["tag"] in self.edits_by_tag and jid not in self.edits:
                self.edits[jid] = dict(self.edits_by_tag[info["tag"]])
            if (
                jid in self.blocked_jids
                or info["tag"] in self.blocked_tags
                or provider in self.blocked_providers
            ):
                self.waiting.set()
            hook = self.on_dispatch
            gate = self.dispatch_gates.get(jid) or self.dispatch_gates.get(sid)

        if role == "planner" and options.get("request") and self.plan_reply:
            rows = json.loads(self.plan_reply)
            plan = dict(kind="pool", host=rows[-1]["assignment"], tasks=rows[:-1])
            reply = self.control(jid, "submit_plan", plan)
            if reply["status"] != "ok":
                raise FixtureFaultError(str(reply))
        if hook is not None:
            hook(info, record)
        if gate is not None:
            if not gate.wait(8):
                raise FixtureFaultError(f"dispatch gate timed out for {jid}")
        if jid in self.hold_upload:
            self.upload_started.set()
            if not self.stop_upload.wait(8):
                raise FixtureFaultError("held upload was never released")
            return "cancelled"
        if jid in self.fail_ack:
            self.fail_ack.remove(jid)
            raise self.Offline("simulated upload ack lost")
        return "running"

    def steer(self, jid: str, mid: str, message: dict) -> bool:
        with self.lock:
            self.call_counts["steer"] += 1
            call_index = self.call_counts["steer"]
            self.steer_calls.append(mid)
            job = self.jobs.get(jid, {})
            provider = job.get("provider", "claude")
            options = dict(job.get("options", {"provider": provider, "mode": "ask"}))
            options.pop("request", None)
            record = inspect_wire_payload(
                kind="steer",
                call_index=call_index,
                jid=jid,
                sid=job.get("sid", ""),
                mid=mid,
                message=message,
                options=options,
                had_private_profile=False,
                private_keys=[],
                expected_user_text=self.expected_prompts.get(mid, ""),
                role=job.get("role", "host"),
                declared_tools=self.declared_tools_by_provider.get(provider, []),
            )
            self.records.append(record)
            self.steer_records_by_jid[jid].append(record)
            if mid in self.steer_reject:
                return False
            if mid not in self.steer_receipts:
                self.steer_receipts[mid] = (jid, deepcopy(message))
                self.steer_received[mid].set()
                if mid not in self.steer_deferred:
                    acks = [steer_ack_frame(mid, True)]
                    if mid in self.duplicate_steer_acks:
                        acks.append(steer_ack_frame(mid, True))
                    self.frames[jid].append(("running", 200 + len(self.steer_receipts), acks))
            if mid in self.steer_disconnect:
                self.steer_disconnect.remove(mid)
                raise self.Offline("simulated steer receipt lost")
            return True

    def _record_usage(self, jid: str, batch: list[dict]) -> None:
        recs = self.records_by_jid.get(jid)
        if not recs:
            return
        for frame in batch:
            if isinstance(frame, dict) and frame.get("type") == "result":
                usage = frame.get("usage")
                if isinstance(usage, dict):
                    recs[-1].usage = {
                        "input_tokens": usage.get("input_tokens"),
                        "output_tokens": usage.get("output_tokens"),
                        "cached_tokens": usage.get("cache_read_input_tokens"),
                        "write_tokens": usage.get("cache_creation_input_tokens"),
                    }
                else:
                    recs[-1].usage = {
                        "input_tokens": None,
                        "output_tokens": None,
                        "cached_tokens": None,
                        "write_tokens": None,
                    }

    def poll(self, jid: str, offset: int) -> tuple[str, int, list[dict]]:
        with self.lock:
            self.call_counts["poll"] += 1
            self.polls[jid].append(offset)
            if self.frames[jid]:
                item = self.frames[jid].popleft()
                if isinstance(item, Exception):
                    raise item
                state, new_offset, batch = item
                self._record_usage(jid, batch)
                return state, new_offset, batch
            if jid in self.cancelled:
                return "cancelled", offset, []
            job = self.jobs[jid]
            sid = job["sid"]
            provider = job["provider"]
            tag = job["tag"]
            if (
                jid in self.blocked_jids
                or tag in self.blocked_tags
                or provider in self.blocked_providers
            ):
                return "running", offset, []
            if jid in self.fail_status_by_jid:
                self.completed_or_failed_jids.add(jid)
                return self.fail_status_by_jid[jid], offset, []
            if self.fail_frame_by_provider[provider]:
                status, err_frame = self.fail_frame_by_provider[provider].popleft()
                batch = [init_frame(sid, model=f"{provider}-model"), err_frame]
                self._record_usage(jid, batch)
                self.completed_or_failed_jids.add(jid)
                return status, offset + 50, batch
            if self.fail_status_by_provider[provider]:
                self.completed_or_failed_jids.add(jid)
                return self.fail_status_by_provider[provider].popleft(), offset, []

            reply = None
            if self.reply_handler is not None:
                reply = self.reply_handler(job, self.records_by_jid[jid][-1])
            if reply is None and jid in self.replies_by_jid:
                reply = self.replies_by_jid.pop(jid)
            if reply is None and self.replies_by_sid[sid]:
                reply = self.replies_by_sid[sid].popleft()
            if reply is None and self.replies_by_tag[tag]:
                reply = self.replies_by_tag[tag].popleft()
            if reply is None:
                if tag == "planner":
                    reply = self.plan_reply
                elif job["role"] == "member":
                    reply = f"{provider} 的独立结论"
                else:
                    reply = self.default_reply

            usage = (
                self.usage_by_jid[jid]
                if jid in self.usage_by_jid
                else self.default_usage
            )
            self.completed_tags.append(tag)
            self.completed_or_failed_jids.add(jid)
            batch = [
                init_frame(sid, model=f"{provider}-model"),
                result_frame(sid, reply, usage=usage),
            ]
            self._record_usage(jid, batch)
            return "ok", offset + 100, batch

    def download(self, jid: str, dest: Path) -> None:
        with self.lock:
            self.call_counts["download"] += 1
            self.downloads.append(jid)
            files = dict(self.jobs[jid]["files"])
            files.update(self.edits.get(jid, {}))
        dest.mkdir(parents=True, exist_ok=True)
        for rel, data in files.items():
            if data is not None:
                target = dest / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)

    def cancel(self, jid: str) -> str:
        with self.lock:
            self.call_counts["cancel"] += 1
            self.cancellations.append(jid)
            self.cancelled.add(jid)
            self.blocked_jids.discard(jid)
            self.stop_upload.set()
            return "cancelled"

    def cleanup(self, jid: str) -> None:
        with self.lock:
            self.call_counts["cleanup"] += 1
            self.cleanups.append(jid)
            self.completed_or_failed_jids.add(jid)

    def reopen(self, jid: str) -> None:
        with self.lock:
            self.completed_or_failed_jids.add(jid)

    def answer(self, jid: str, request_id: str, choice: str) -> bool:
        with self.lock:
            self.call_counts["answer"] += 1
            self.answers.append((jid, request_id, choice))
            return True

    def doctor(self) -> dict:
        return {"online": True, "auth": True, "version": "sim-1.0", "message": "synthetic runner"}

    def metrics_for(self, jid: str) -> BoundaryRecord:
        with self.lock:
            recs = self.records_by_jid.get(jid)
            if not recs:
                raise FixtureFaultError(f"no dispatch record captured for jid={jid}")
            return recs[-1]

    def steer_records(self, jid: str) -> list[BoundaryRecord]:
        with self.lock:
            return list(self.steer_records_by_jid.get(jid, ()))

    def summary_report(self) -> dict:
        with self.lock:
            return {
                "call_counts": dict(self.call_counts),
                "records": [rec.to_metrics_dict() for rec in self.records],
            }


class RemoteTransportProxy:
    """Distinct transport object for Claude so engine.py sees `runner is not self.runners`.

    Delegates all operations to the shared FakeOrchestrationRunner so every
    channel shares one unified recorder, call counter, and scriptable state.
    """

    Offline = FakeOrchestrationRunner.Offline

    def __init__(self, runner: FakeOrchestrationRunner) -> None:
        self._runner = runner
        self.target = ""

    @property
    def stop_upload(self):
        return self._runner.stop_upload

    def for_target(self, target: str | None):
        self.target = "" if target in (None, "") else str(target)
        return self

    def dispatch(self, jid: str, sid: str, base: Path, message: dict, options: dict, **private) -> str:
        return self._runner.dispatch(jid, sid, base, message, options, **private)

    def steer(self, jid: str, mid: str, message: dict) -> bool:
        return self._runner.steer(jid, mid, message)

    def poll(self, jid: str, offset: int) -> tuple[str, int, list[dict]]:
        return self._runner.poll(jid, offset)

    def download(self, jid: str, dest: Path) -> None:
        self._runner.download(jid, dest)

    def cancel(self, jid: str) -> str:
        return self._runner.cancel(jid)

    def cleanup(self, jid: str) -> None:
        self._runner.cleanup(jid)

    def doctor(self) -> dict:
        return self._runner.doctor()


class HarnessEngine(engine.Engine):
    """Real Engine with deterministic synchronization hooks and fast polling."""

    def __init__(self, root: Path, runner: FakeOrchestrationRunner):
        self.changed = threading.Condition()
        self.pending = 0
        self.history: list[dict] = []
        super().__init__(root, runner, self.observe)

    def observe(self, event: dict) -> None:
        with self.changed:
            self.history.append(json.loads(json.dumps(event, ensure_ascii=False)))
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

        super().background(work)

    def pause(self, jid, duration):
        super().pause(jid, min(duration, 0.02))

    def wait(self, predicate: Callable[[], bool], timeout: float = 12.0) -> None:
        with self.changed:
            if not self.changed.wait_for(predicate, timeout=timeout):
                raise FixtureFaultError(
                    f"checkpoint not reached within {timeout}s; recent={self.history[-4:]}"
                )

    def event(
        self,
        jid: str,
        phase: str | None = None,
        where: Callable[[dict], bool] = lambda _t: True,
        timeout: float = 12.0,
    ) -> None:
        def found() -> bool:
            return any(
                e.get("kind") == "turn"
                and (t := e["turn"])["jid"] == jid
                and (phase is None or t["phase"] == phase)
                and where(t)
                for e in self.history
            )

        self.wait(found, timeout=timeout)

    def idle(self, allow_problem: bool = False, timeout: float = 12.0) -> None:
        self.wait(lambda: self.pending == 0, timeout=timeout)
        errors = [x for x in self.history if x.get("kind") == "problem"]
        if errors and not allow_problem:
            raise FixtureFaultError(f"unexpected engine background errors: {errors}")

    def stop(self) -> None:
        self.shutdown()
        self.transport.stop_upload.set()
        self.idle(allow_problem=True)


class OrchestrationHarness:
    """Self-contained temporary workspace, fake runner, and real Engine lifecycle."""

    def __init__(
        self,
        *,
        enabled: list[str] | None = None,
        deepseek_key: str = "synthetic-deepseek-key",
        custom_providers: list[dict] | None = None,
        tools_config: dict | None = None,
    ) -> None:
        self._stack = ExitStack()
        self._temp = self._stack.enter_context(TemporaryDirectory(prefix="Liny-E2E-"))
        self.root = Path(self._temp).resolve()
        self.store = self.root / "store"
        self.store.mkdir(parents=True, exist_ok=True)
        self.attachments_dir = self.root / "attachments"
        self.attachments_dir.mkdir(parents=True, exist_ok=True)

        self.runner = FakeOrchestrationRunner()
        self.remote_transport = RemoteTransportProxy(self.runner)
        self._stack.enter_context(
            patch.object(engine.localrun, "LocalRunner", return_value=self.runner)
        )
        self._enabled = list(enabled) if enabled is not None else list(ALL_BUILTIN_PROVIDERS)
        self._deepseek_key = deepseek_key
        self._custom_providers = list(custom_providers) if custom_providers is not None else None
        self._had_custom = bool(custom_providers)

        if tools_config is not None:
            self.write_tools_config(**tools_config)

        self.engine: HarnessEngine | None = None
        self.start()

    def close(self) -> None:
        try:
            if self.engine is not None:
                self.engine.stop()
                self.engine = None
        finally:
            if self._had_custom:
                providers.install_custom({})
            self._stack.close()

    def __enter__(self) -> "OrchestrationHarness":
        return self

    def __exit__(self, *_exc) -> None:
        self.close()

    def start(self, *, restore: bool = True) -> HarnessEngine:
        eng = HarnessEngine(self.store, self.remote_transport)
        cfg: dict[str, Any] = {
            "enabled": list(self._enabled),
            "deepseekKey": self._deepseek_key,
        }
        if self._custom_providers is not None:
            cfg["customProviders"] = copy.deepcopy(self._custom_providers)
            self._had_custom = True
        eng.configure_agents(cfg)
        if restore:
            eng.restore()
        self.engine = eng
        def control(jid, action, args, cid=None):
            import execution
            turn = eng.turns.get(jid) or eng.child_jobs[jid]
            return eng.handle_control(action, args, dict(execution.identity(turn), call_id=cid or uid()))
        self.runner.control = control
        return eng

    def restart(self) -> HarnessEngine:
        if self.engine is not None:
            self.engine.stop()
            self.engine = None
        return self.start(restore=True)

    def configure_agents(
        self,
        *,
        enabled: list[str] | None = None,
        deepseek_key: str | None = None,
        custom_providers: list[dict] | None = None,
    ) -> None:
        if enabled is not None:
            self._enabled = list(enabled)
        if deepseek_key is not None:
            self._deepseek_key = deepseek_key
        if custom_providers is not None:
            self._custom_providers = list(custom_providers)
            self._had_custom = True
        assert self.engine is not None
        cfg: dict[str, Any] = {
            "enabled": list(self._enabled),
            "deepseekKey": self._deepseek_key,
        }
        if self._custom_providers is not None:
            cfg["customProviders"] = copy.deepcopy(self._custom_providers)
        self.engine.configure_agents(cfg)

    def write_tools_config(
        self,
        *,
        enabled: bool = False,
        servers: list[dict] | tuple[dict, ...] = (),
        macbook_commands: bool = False,
    ) -> Path:
        path = self.store / "Tools.json"
        payload = {
            "enabled": enabled,
            "servers": list(servers),
            "macbookCommands": macbook_commands,
        }
        path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        return path

    def create_project(self, name: str = "project", files: dict[str, str] | None = None) -> Path:
        project = self.root / name
        project.mkdir(parents=True, exist_ok=True)
        defaults = {"README.md": "# Synthetic Project\n", "app.py": "print('hello')\n"}
        if files:
            defaults.update(files)
        for rel, body in defaults.items():
            p = project / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(body, encoding="utf-8")
        return project

    def make_png(self, name: str = "screen.png") -> dict:
        path = self.attachments_dir / f"{uid()[:8]}-{name}"
        path.write_bytes(TINY_PNG)
        return {"kind": "image", "id": uid(), "name": name, "path": str(path)}

    def make_text_file(self, name: str = "notes.txt", content: str = "合成文本附件\n") -> dict:
        path = self.attachments_dir / f"{uid()[:8]}-{name}"
        path.write_text(content, encoding="utf-8")
        return {"kind": "file", "id": uid(), "name": name, "path": str(path)}

    def make_ref(self, project: Path, relpath: str) -> dict:
        path = (project / relpath).resolve()
        return {"kind": "reference", "id": uid(), "name": path.name, "path": str(path)}

    def send(
        self,
        project: Path,
        sid: str,
        prompt: str,
        *,
        provider: str = "claude",
        mode: str = "ask",
        jid: str | None = None,
        **kwargs,
    ) -> str:
        assert self.engine is not None
        jid = jid or uid()
        self.runner.expected_prompts[jid] = prompt if prompt else ""
        msg = {
            "op": "send",
            "jid": jid,
            "sid": sid,
            "project": str(project),
            "provider": provider,
            "mode": mode,
            "prompt": prompt,
            **kwargs,
        }
        self.engine.command(msg)
        return jid

    def steer(
        self,
        project: Path,
        sid: str,
        target_jid: str,
        prompt: str,
        *,
        provider: str = "claude",
        mode: str = "ask",
        mid: str | None = None,
        **kwargs,
    ) -> str:
        assert self.engine is not None
        mid = mid or uid()
        self.runner.expected_prompts[mid] = prompt if prompt else ""
        msg = {
            "op": "send",
            "jid": mid,
            "sid": sid,
            "project": str(project),
            "provider": provider,
            "mode": mode,
            "prompt": prompt,
            "steerTo": target_jid,
            **kwargs,
        }
        self.engine.command(msg)
        return mid

    def answer_question(
        self,
        jid: str,
        qid: str,
        *,
        request_id: str | None = None,
        choice: str | None = None,
        answer: str | None = None,
        dismiss: bool = False,
    ) -> dict:
        assert self.engine is not None
        ticket = uid()
        payload: dict[str, Any] = {
            "op": "answerQuestion",
            "jid": jid,
            "id": qid,
            "requestID": request_id or uid(),
            "ticket": ticket,
        }
        if choice is not None:
            payload["choice"] = choice
        if answer is not None:
            payload["answer"] = answer
        if dismiss:
            payload["dismiss"] = True
        self.engine.command(payload)
        return next(
            e
            for e in reversed(self.engine.history)
            if e.get("kind") == "answerReceipt" and e.get("ticket") == ticket
        )

    def control_proposal(self, jid: str, action: str, **kwargs) -> dict:
        assert self.engine is not None
        ticket = uid()
        self.engine.command(
            {
                "op": "teamProposal",
                "jid": jid,
                "action": action,
                "ticket": ticket,
                **kwargs,
            }
        )
        return next(
            e
            for e in reversed(self.engine.history)
            if e.get("kind") == "controlReceipt" and e.get("ticket") == ticket
        )

    def finish(self, jid: str, expected_phase: str = "done") -> dict:
        assert self.engine is not None
        self.engine.idle()
        turn = self.engine.turns[jid]
        if turn["phase"] != expected_phase:
            raise FixtureFaultError(
                f"turn {jid} ended in phase={turn['phase']!r} (expected {expected_phase!r}), "
                f"error={turn.get('error')!r}"
            )
        return turn

    def turn_body(self, jid: str) -> str:
        assert self.engine is not None
        turn = self.engine.turns[jid]
        return "\n".join(b["body"] for b in turn["blocks"] if b["kind"] == "text")


def collect_a5_baseline() -> dict:
    """Run standardized A5 scenarios on synthetic projects and return baseline metrics."""
    report: dict[str, Any] = {}
    with OrchestrationHarness() as h:
        project = h.create_project(
            "baseline-proj",
            {
                "docs/Spec-PRD.md": "# Spec PRD\n目标：验证端到端协作。\n",
                "docs/Spec-TODO.md": "# Spec TODO\n- [ ] T1 修改 app.py\n- [ ] T2 补充 README.md\n",
            },
        )
        # 1. Ordinary Q&A (ask): turn 1 (with tokens) & turn 2 (follow-up, without tokens)
        sid_qa = uid()
        jid_qa1 = h.send(project, sid_qa, "推送上线吧", provider="codex", mode="ask")
        h.finish(jid_qa1)
        report["qa_ask_turn1_codex"] = h.runner.metrics_for(jid_qa1).to_metrics_dict()

        jid_qa2 = uid()
        h.runner.usage_by_jid[jid_qa2] = None  # Simulate missing token telemetry
        h.send(project, sid_qa, "只确认一下分支名", provider="codex", mode="ask", jid=jid_qa2)
        h.finish(jid_qa2)
        report["qa_ask_turn2_codex_no_tokens"] = h.runner.metrics_for(jid_qa2).to_metrics_dict()

        # 2. Project Edit (edit): turn 1 & turn 2 on claude and codex
        sid_edit = uid()
        jid_ed1 = h.send(project, sid_edit, "推送上线吧", provider="claude", mode="edit")
        h.finish(jid_ed1)
        report["edit_turn1_claude"] = h.runner.metrics_for(jid_ed1).to_metrics_dict()

        jid_ed2 = h.send(project, sid_edit, "把按钮文案也改一下", provider="claude", mode="edit")
        h.finish(jid_ed2)
        report["edit_turn2_claude"] = h.runner.metrics_for(jid_ed2).to_metrics_dict()

        sid_edit_codex = uid()
        jid_ed_cx = h.send(project, sid_edit_codex, "推送上线吧", provider="codex", mode="edit")
        h.finish(jid_ed_cx)
        report["edit_turn1_codex"] = h.runner.metrics_for(jid_ed_cx).to_metrics_dict()

        # 3. Document Collaboration (PRD/TODO swarm pool)
        sid_doc = uid()
        doc_start_idx = len(h.runner.records)
        h.runner.plan_reply = json.dumps(
            [
                {"id": "T1", "assignment": "修改 app.py", "scopes": ["app.py"]},
                {"id": "T2", "assignment": "补充 README.md", "scopes": ["README.md"]},
                {"host": True, "assignment": "整合与验证"},
            ],
            ensure_ascii=False,
        )
        refs = [h.make_ref(project, "docs/Spec-PRD.md"), h.make_ref(project, "docs/Spec-TODO.md")]
        jid_doc = h.send(
            project,
            sid_doc,
            "按这两份文档开始开发",
            provider="claude",
            mode="edit",
            swarm=True,
            attachments=refs,
            agentPresets=[
                {"provider": "claude", "model": ""},
                {"provider": "codex", "model": ""},
                {"provider": "agy", "model": ""},
            ],
            members=[
                {"provider": "codex", "model": "", "effort": ""},
                {"provider": "agy", "model": "", "effort": ""},
            ],
        )
        h.finish(jid_doc)
        doc_records = h.runner.records[doc_start_idx:]
        report["doc_collab_swarm"] = {
            "total_dispatches": len(doc_records),
            "roles": [r.role for r in doc_records],
            "host_final": h.runner.metrics_for(jid_doc).to_metrics_dict(),
            "planner": next(r.to_metrics_dict() for r in doc_records if r.role == "planner"),
            "members": [r.to_metrics_dict() for r in doc_records if r.role == "member"],
        }
        report["total_runner_calls"] = dict(h.runner.call_counts)
    return report
