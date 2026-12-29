"""One Codex app-server turn over private stdio, with steering and approvals."""

from __future__ import annotations

import json
import os
from pathlib import Path
import selectors
import queue
import threading
import uuid
from collections import Counter

import codex_approval
import provider_registry as providers
from history_codex import MATERIAL
from provider_stream import PublicError

_THREAD_FALLBACK_ID = "thread-fallback"
_CONTEXT_ID = "context"
_CHINESE_LANGS = {
    "zh",
    "zh-cn",
    "zh_cn",
    "zh-hans",
    "simplified chinese",
    "简体中文",
    "中文",
}


def policy(access):
    if access not in ("ask", "auto", "full"):
        raise PublicError("无法识别 Codex 权限。")
    return {
        "approvalPolicy": "never" if access == "full" else "on-request",
        "approvalsReviewer": "auto_review" if access == "auto" else "user",
        "sandbox": "danger-full-access" if access == "full" else "workspace-write",
    }


def _capability(capabilities, *names, default=True):
    for name in names:
        if name not in capabilities:
            continue
        value = capabilities[name]
        if isinstance(value, bool):
            return value
        if isinstance(value, dict):
            for key in ("supported", "enabled", "available"):
                if isinstance(value.get(key), bool):
                    return value[key]
    return default


def _merge_config(base, override):
    if base is None and override is None:
        return {}
    if base is not None and not isinstance(base, dict):
        raise PublicError("Codex 线程配置格式无效。")
    if override is not None and not isinstance(override, dict):
        raise PublicError("Codex 线程配置格式无效。")
    merged = {}
    for source in (base or {}, override or {}):
        for key, value in source.items():
            if not isinstance(key, str) or not key:
                raise PublicError("Codex 线程配置键名无效。")
            if isinstance(value, dict) and isinstance(merged.get(key), dict):
                merged[key] = _merge_config(merged[key], value)
            else:
                try:
                    merged[key] = json.loads(json.dumps(value, ensure_ascii=False))
                except (TypeError, ValueError) as exc:
                    raise PublicError("Codex 线程配置无法序列化。") from exc
    return merged


def _instruction_parts(value):
    if value is None:
        return []
    if isinstance(value, str):
        return [value] if value.strip() else []
    if isinstance(value, (list, tuple)):
        parts = []
        for item in value:
            if not isinstance(item, str):
                raise PublicError("Codex 运行指令必须为文本。")
            if item.strip():
                parts.append(item)
        return parts
    raise PublicError("Codex 运行指令格式无效。")


def _dedupe_instructions(parts):
    deduped = []
    seen = set()
    for part in parts:
        normalized = part.replace("\r\n", "\n").replace("\r", "\n")
        for block in normalized.split("\n\n"):
            key = block.strip()
            if key and key not in seen:
                seen.add(key)
                deduped.append(key)
    return "\n\n".join(deduped)


def build_developer_instructions(
    runtime, *, options=None, consult=False, resumed=False, structured=True
):
    """Compose necessary runtime developer instructions without duplicating or elevating context."""
    runtime = runtime if isinstance(runtime, dict) else {}
    options = options if isinstance(options, dict) else {}
    explicit = []
    for source in (options, runtime):
        for key in ("developerInstructions", "developer_instructions", "instructions"):
            explicit.extend(_instruction_parts(source.get(key)))
    directives = _instruction_parts(runtime.get("directives"))

    parts = list(explicit)
    if not explicit and structured and runtime:
        role = runtime.get("role")
        mode = runtime.get("mode")
        if consult or role == "consultant":
            parts.append(
                "你是本次受邀回答的 ChatGPT。请直接回答用户的原问题，不要再委派或咨询其他智能体。"
                "只可查阅当前项目副本，不要修改文件或执行会改变环境的操作。"
            )
        elif role == "worker" or runtime.get("noDelegate") or runtime.get("no_delegate"):
            parts.append("role=worker。请直接完成本轮任务，不要委派给其他智能体。")
        elif isinstance(role, str) and role.strip():
            parts.append(f"当前角色为 {role.strip()}，仅执行职责范围内的操作。")

        if mode == "edit":
            parts.append("本轮为编辑模式，只使用文件读写与补丁工具，不运行终端命令。")
        elif mode == "ask" and not consult:
            parts.append("本轮为问答模式，只查阅信息并回答，不要修改项目文件或执行会改变环境的操作。")

        workspace_copy = runtime.get("workspaceCopy", runtime.get("workspace_copy"))
        if isinstance(workspace_copy, str) and workspace_copy.strip():
            parts.append(workspace_copy)
        elif workspace_copy is True:
            parts.append("当前工作目录为隔离的项目副本，请在当前副本内完成修改。")

        merge_rules = runtime.get("mergeRules", runtime.get("merge_rules"))
        if isinstance(merge_rules, str) and merge_rules.strip():
            parts.append(merge_rules)

        language = runtime.get("language")
        if isinstance(language, str) and language.strip().lower() in _CHINESE_LANGS:
            parts.append("除非用户另有要求，请用简体中文回答。")
        elif consult:
            parts.append("除非用户另有要求，请用简体中文回答。")

    parts.extend(directives)
    combined = _dedupe_instructions(parts)
    if not combined:
        return None
    if resumed:
        if (
            runtime.get("instructionsSynced") is True
            or runtime.get("instructions_synced") is True
            or runtime.get("skipDeveloperInstructionsOnResume") is True
        ):
            return None
        for key in (
            "appliedDeveloperInstructions",
            "applied_developer_instructions",
            "previousDeveloperInstructions",
            "previous_developer_instructions",
        ):
            previous = runtime.get(key)
            if isinstance(previous, str) and _dedupe_instructions([previous]) == combined:
                return None
    return combined


def build_user_inputs(user, extra_images=(), *, allow_attachments=True):
    """Build pure Codex UserInput items from real user text and attachments only."""
    if not isinstance(user, dict):
        raise PublicError("执行请求缺少有效的用户输入。")
    text = user.get("text", "")
    if not isinstance(text, str):
        raise PublicError("用户输入正文必须为文本。")
    attachments = user.get("attachments", ())
    if attachments is None:
        attachments = ()
    if not isinstance(attachments, (list, tuple)):
        raise PublicError("用户附件列表格式无效。")

    resolved_extras = [str(p) for p in (extra_images or ())]
    if not allow_attachments and (attachments or resolved_extras):
        raise PublicError("当前 Codex 协议不支持附件输入。")

    items = []
    if text != "":
        items.append({"type": "text", "text": text, "text_elements": []})

    seen_image_paths = set()
    extra_cursor = 0

    for entry in attachments:
        if isinstance(entry, (str, os.PathLike)):
            path_str = str(entry)
            if not path_str:
                raise PublicError("图片附件路径无效。")
            items.append({"type": "localImage", "path": path_str})
            seen_image_paths.add(path_str)
            continue
        if not isinstance(entry, dict):
            raise PublicError("Codex 不支持这类附件。")
        kind = entry.get("type") or entry.get("kind")
        if kind in ("localImage", "local_image"):
            path = entry.get("path")
            if not isinstance(path, (str, os.PathLike)) or not str(path):
                raise PublicError("图片附件路径无效。")
            path_str = str(path)
            item = {"type": "localImage", "path": path_str}
            if entry.get("detail") is not None:
                item["detail"] = entry["detail"]
            items.append(item)
            seen_image_paths.add(path_str)
        elif kind == "image":
            if entry.get("path"):
                path_str = str(entry["path"])
                item = {"type": "localImage", "path": path_str}
                if entry.get("detail") is not None:
                    item["detail"] = entry["detail"]
                items.append(item)
                seen_image_paths.add(path_str)
            elif entry.get("url"):
                items.append({"type": "image", "url": str(entry["url"])})
            elif entry.get("fileId"):
                items.append({"type": "image", "fileId": str(entry["fileId"])})
            elif extra_cursor < len(resolved_extras):
                path_str = resolved_extras[extra_cursor]
                extra_cursor += 1
                items.append({"type": "localImage", "path": path_str})
                seen_image_paths.add(path_str)
            else:
                raise PublicError("图片附件缺少本地文件路径。")
        elif kind in ("file", "mention", "reference"):
            path = entry.get("path")
            if not isinstance(path, (str, os.PathLike)) or not str(path):
                raise PublicError("文件附件路径无效。")
            path_str = str(path)
            name = entry.get("name") or Path(path_str).name or path_str
            items.append({"type": "mention", "name": str(name), "path": path_str})
        elif kind == "skill":
            path = entry.get("path")
            name = entry.get("name")
            if not path or not name:
                raise PublicError("技能附件参数无效。")
            items.append({"type": "skill", "name": str(name), "path": str(path)})
        else:
            raise PublicError("Codex 不支持这类附件。")

    for path_str in resolved_extras[extra_cursor:]:
        if path_str not in seen_image_paths:
            items.append({"type": "localImage", "path": path_str})
            seen_image_paths.add(path_str)

    return items


def _inputs(prompt, images):
    return build_user_inputs({"text": prompt, "attachments": []}, images)


def normalize_context(context, *, resumed=False):
    """Validate sourced context items, deduplicate, and skip native history replay on resume."""
    if context is None:
        return [], []
    if not isinstance(context, (list, tuple)):
        raise PublicError("执行请求的上下文资料格式无效。")
    active = []
    skipped = []
    seen = set()
    for item in context:
        if not isinstance(item, dict):
            raise PublicError("执行请求的上下文资料条目格式无效。")
        source = item.get("source")
        kind = item.get("kind")
        if (
            not isinstance(source, str)
            or not source.strip()
            or not isinstance(kind, str)
            or not kind.strip()
            or "data" not in item
        ):
            raise PublicError("执行请求的上下文资料缺少来源、类型或数据。")
        try:
            fingerprint = (
                source,
                kind,
                json.dumps(item["data"], ensure_ascii=False, sort_keys=True),
            )
        except (TypeError, ValueError) as exc:
            raise PublicError("执行请求的上下文资料无法序列化。") from exc
        if fingerprint in seen:
            skipped.append({"item": item, "reason": "duplicate"})
            continue
        seen.add(fingerprint)
        if resumed and (
            source == "history"
            or kind in ("history", "history_replay", "replay")
            or item.get("in_session") is True
            or item.get("inSession") is True
            or item.get("same_platform") is True
            or item.get("samePlatform") is True
        ):
            skipped.append({"item": item, "reason": "already_in_native_thread"})
            continue
        active.append(item)
    return active, skipped


def thread_material(items, room):
    """The round's sourced data as one message of about ``room`` characters.

    Attached files are the only data without a limit of their own, so they give
    way first. Whatever does not fit is named and stays readable on request.
    """
    rows = [json.dumps(item, ensure_ascii=False, separators=(",", ":")) for item in items]
    kept, left = set(), []
    for index in sorted(
        range(len(rows)), key=lambda i: (items[i]["kind"] == "file", len(rows[i]))
    ):
        if len(rows[index]) <= room:
            room -= len(rows[index])
            kept.add(index)
        else:
            left.append(index)
    text = MATERIAL + "[" + ",".join(rows[index] for index in sorted(kept)) + "]"
    if left:
        names = []
        for index in sorted(left):
            data = items[index]["data"]
            name = data.get("name") if isinstance(data, dict) else ""
            names.append(str(name or items[index]["kind"]))
        text += (
            f"\n另有 {len(left)} 项太长，没有附在这里，需要时用 get_context 读取："
            + "、".join(names)
        )
    return text


def normalize_request(options, prompt="", images=(), request=None):
    """Normalize either a version=1 structured request or legacy (prompt, images)."""
    options = options if isinstance(options, dict) else {}
    raw = request
    extra_images = images or ()
    if raw is None and isinstance(prompt, dict):
        raw = prompt
    elif raw is None:
        candidate = options.get("request")
        if candidate is None:
            candidate = options.get("executionRequest")
        if candidate is not None:
            raw = candidate

    if raw is not None:
        if not isinstance(raw, dict):
            raise PublicError("执行请求格式无效。")
        if "version" in raw and (
            type(raw["version"]) is not int or raw["version"] != 1
        ):
            raise PublicError("不支持的 Codex 执行请求版本。")
        user = raw.get("user")
        if not isinstance(user, dict):
            raise PublicError("执行请求缺少有效的用户输入。")
        runtime = raw.get("runtime")
        if runtime is None:
            runtime = {}
        elif not isinstance(runtime, dict):
            raise PublicError("执行请求的运行配置格式无效。")
        capabilities = raw.get("capabilities")
        if capabilities is None:
            capabilities = {}
        elif not isinstance(capabilities, dict):
            raise PublicError("执行请求的能力声明格式无效。")
        attachments = user.get("attachments", ())
        if attachments is None:
            attachments = ()
        elif not isinstance(attachments, (list, tuple)):
            raise PublicError("用户附件列表格式无效。")
        context = raw.get("context", ())
        if context is None:
            context = ()
        elif not isinstance(context, (list, tuple)):
            raise PublicError("执行请求的上下文资料格式无效。")
        return {
            "version": 1,
            "user": {
                "text": user["text"] if "text" in user else "",
                "attachments": list(attachments),
            },
            "runtime": dict(runtime),
            "context": list(context),
            "capabilities": dict(capabilities),
            "_structured": True,
            "_extra_images": tuple(extra_images),
        }

    if not isinstance(prompt, str):
        raise PublicError("用户输入正文必须为文本。")
    capabilities = options.get("capabilities")
    if capabilities is None:
        capabilities = {}
    elif not isinstance(capabilities, dict):
        raise PublicError("能力声明格式无效。")
    return {
        "version": 1,
        "user": {"text": prompt, "attachments": []},
        "runtime": {},
        "context": [],
        "capabilities": dict(capabilities),
        "_structured": False,
        "_extra_images": tuple(extra_images),
    }


def _steer_inputs(entry, *, allow_attachments=True):
    if not isinstance(entry, dict):
        raise ValueError("invalid steer entry")
    if "version" in entry and (
        type(entry["version"]) is not int or entry["version"] != 1
    ):
        raise ValueError("unsupported steer version")
    if isinstance(entry.get("user"), dict):
        user = entry["user"]
        extra_images = entry.get("images") or ()
    elif "prompt" in entry:
        user = {"text": entry["prompt"], "attachments": entry.get("attachments") or ()}
        extra_images = entry.get("images") or ()
    elif "text" in entry or "attachments" in entry:
        user = {
            "text": entry.get("text", ""),
            "attachments": entry.get("attachments") or (),
        }
        extra_images = entry.get("images") or ()
    else:
        raise ValueError("missing steer input")
    items = build_user_inputs(user, extra_images, allow_attachments=allow_attachments)
    if not items:
        raise ValueError("empty steer input")
    if len(items) == 1 and items[0]["type"] == "text" and items[0]["text"].isspace():
        raise ValueError("whitespace steer input")
    return items


def _is_unsupported_developer_instructions_error(error) -> bool:
    if not isinstance(error, dict):
        return False
    code = error.get("code")
    detail = f"{error.get('message') or ''} {error.get('data') or ''}".lower()
    if any(
        token in detail
        for token in (
            "not found",
            "no such thread",
            "missing thread",
            "unknown thread",
            "unauthorized",
            "auth",
        )
    ):
        return False
    if "developerinstructions" in detail or "developer_instructions" in detail:
        return True
    return code == -32602


class Session:
    def __init__(
        self, stream, workspace, stage, options, prompt="", images=(), *, request=None
    ):
        options = options if isinstance(options, dict) else {}
        self.stream = stream
        self.work = stage / ".local"
        self.outgoing = bytearray()
        normalized = normalize_request(options, prompt, images, request=request)
        self.request_payload = {
            "version": normalized["version"],
            "user": normalized["user"],
            "runtime": normalized["runtime"],
            "context": normalized["context"],
            "capabilities": normalized["capabilities"],
        }
        runtime = normalized["runtime"]
        self.capabilities = normalized["capabilities"]
        self.degradations = []
        self.native = None
        self.replies = queue.SimpleQueue()
        if normalized["_structured"] and options.get("control_identity"):
            self.native = codex_approval.QuestionAdapter(
                binding=options["control_identity"], capabilities=self.capabilities,
                on_rpc_reply=lambda frame: self.send(**frame), on_request=self._ask_native,
            )
        self.consult = bool(options.get("consult", False) or runtime.get("consult", False))
        self.resumed = bool(stream.expected) and not self.consult
        if self.resumed and not _capability(
            self.capabilities, "resume", "native_resume", "nativeResume", default=True
        ):
            raise PublicError("当前 Codex 协议不支持原生恢复会话。")

        self.context, self.skipped_context = normalize_context(
            normalized["context"], resumed=self.resumed
        )
        access_level = runtime.get(
            "codexAccess", runtime.get("codex_access", options.get("codexAccess", "full"))
        )
        self.access = (
            dict(sandbox="read-only", approvalPolicy="never", approvalsReviewer="user")
            if self.consult else policy(access_level)
        )
        self.thread = dict(cwd=str(workspace), modelProvider="openai", **self.access)
        if self.consult:
            self.thread["ephemeral"] = True
        if stream.model:
            self.thread["model"] = stream.model
        if self.resumed:
            self.thread.update(threadId=stream.expected, excludeTurns=True)

        merged_config = _merge_config(options.get("config"), runtime.get("config"))
        if merged_config:
            self.thread["config"] = merged_config

        instructions = build_developer_instructions(
            runtime,
            options=options,
            consult=self.consult,
            resumed=self.resumed,
            structured=normalized["_structured"],
        )
        self.degraded_instructions = False
        if instructions:
            if _capability(
                self.capabilities,
                "developer_instructions",
                "developerInstructions",
                "separate_instructions",
                "separateInstructions",
                "independent_instructions",
                "independentInstructions",
                "system_instructions",
                "systemInstructions",
                default=True,
            ):
                self.thread["developerInstructions"] = instructions
            else:
                self.degraded_instructions = True
                self._record_degradation(
                    "developer_instructions",
                    "当前能力配置不支持 developerInstructions，已跳过线程运行指令并保留原始用户输入。",
                    "omit_developer_instructions",
                )

        allow_attachments = _capability(
            self.capabilities, "attachments", "images", default=True
        )
        user_inputs = build_user_inputs(
            normalized["user"],
            normalized["_extra_images"],
            allow_attachments=allow_attachments,
        )
        if not user_inputs and not any(row.get("source") == "system_continuation" for row in normalized["context"]):
            raise PublicError("缺少可发送的用户输入或附件。")
        self.turn = {"input": user_inputs}
        effort = runtime.get("effort") or options.get("effort")
        if effort:
            self.turn["effort"] = effort
        # A per-turn override also resets a global Fast preference when the
        # composer says Standard. Never change the native thread on resume.
        has_fast = (
            "codexFast" in options
            or "codexFast" in runtime
            or "codex_fast" in runtime
        )
        if has_fast:
            fast = runtime.get(
                "codexFast", runtime.get("codex_fast", options.get("codexFast"))
            )
            if not isinstance(fast, bool):
                raise PublicError("无法识别 ChatGPT 的快速模式设置。")
            self.turn["serviceTierForTurn"] = "priority" if fast else "default"
        self.startup_reply = 0
        self.awaiting_thread_fallback = False
        self.awaiting_context = False
        self.turn_id = None
        self.early_turn = None
        self.early = []
        self.next_steer = 0
        self.steering = None
        self.steer_unsent = 0
        self.pending = {}
        self.request_ids = set()
        self.stopping = False
        self.items = {}
        self.usage = Counter()
        self.usage_totals = set()
        self.done = False
        self.send(
            id=1,
            method="initialize",
            params={
                "clientInfo": {"name": "liny", "title": "Liny", "version": "2.0.0"},
                "capabilities": {"experimentalApi": True},
            },
        )

    def _record_degradation(self, capability, reason, fallback):
        entry = {"capability": capability, "reason": reason, "fallback": fallback}
        if entry not in self.degradations:
            self.degradations.append(entry)

    def send(self, **frame):
        self.outgoing.extend(json.dumps(frame, ensure_ascii=False).encode() + b"\n")

    def steer(self):
        # One in flight keeps input ordered without blocking stream or approvals.
        if (
            self.steering
            or not self.turn_id
            or self.stopping
            or self.done
            or self.consult
        ):
            return
        path = next(self.work.glob(f"steer-{self.next_steer}-*"), None)
        if path is None:
            return
        self.next_steer += 1
        self.steering = path.name.rsplit("-", 1)[1]
        if not _capability(
            self.capabilities,
            "steering",
            "mid_turn_steering",
            "midTurnSteering",
            "turn_steer",
            "turnSteer",
            default=True,
        ):
            self._record_degradation(
                "steering",
                "当前 Codex 协议不支持中途引导，已拒绝追加输入。",
                "reject_steer",
            )
            self.steer_ack(False)
            return
        try:
            entry = json.loads(path.read_bytes())
            allow_attachments = _capability(
                self.capabilities, "attachments", "images", default=True
            )
            inputs = _steer_inputs(entry, allow_attachments=allow_attachments)
        except (OSError, ValueError, KeyError, TypeError, PublicError):
            self.steer_ack(False)
            return
        self.send(
            id="steer-" + self.steering,
            method="turn/steer",
            params={
                "threadId": self.stream.native,
                "expectedTurnId": self.turn_id,
                "clientUserMessageId": self.steering,
                "input": inputs,
            },
        )
        # Later approval replies can share the queue behind this request.
        self.steer_unsent = len(self.outgoing)

    def steer_ack(self, accepted):
        self.stream.emit(
            {"type": "steer_ack", "id": self.steering, "accepted": accepted}
        )
        self.steering = None

    def _on_thread_ready(self, result):
        expected = {
            "danger-full-access": "dangerFullAccess",
            "workspace-write": "workspaceWrite",
            "read-only": "readOnly",
        }[self.access["sandbox"]]
        if (
            result["sandbox"]["type"] != expected
            or result.get("approvalPolicy") != self.access["approvalPolicy"]
            or result.get("approvalsReviewer") != self.access["approvalsReviewer"]
        ):
            raise PublicError(
                "本机 Codex 返回的权限与所选档位不一致，请检查 Codex 的权限配置。"
            )
        self.stream._init(result["thread"]["id"], result["model"])
        self.turn["threadId"] = self.stream.native
        if not self.context:
            self.send(id=3, method="turn/start", params=self.turn)
            return
        # Codex shows the model about 10,000 tokens of a tool result and drops
        # the middle, so a long history cannot arrive through get_context.
        self.awaiting_context = True
        text = thread_material(
            self.context, providers.reply_chars("codex", self.stream.model)
        )
        self.send(
            id=_CONTEXT_ID,
            method="thread/inject_items",
            params={
                "threadId": self.stream.native,
                "items": [
                    {
                        "type": "message",
                        "role": "assistant",
                        "content": [{"type": "output_text", "text": text}],
                    }
                ],
            },
        )

    def response(self, frame):
        rid = frame["id"]
        if isinstance(rid, str) and rid.startswith("steer-"):
            if (self.steering and not self.steer_unsent
                    and rid == "steer-" + self.steering):
                if "error" in frame and isinstance(frame["error"], dict):
                    if frame["error"].get("code") == -32601:
                        self._record_degradation(
                            "steering",
                            "旧版 Codex 不支持 turn/steer，已拒绝中途引导。",
                            "reject_steer",
                        )
                result = frame.get("result")
                self.steer_ack(
                    "error" not in frame
                    and isinstance(result, dict)
                    and result.get("turnId") == self.turn_id
                )
            return
        if rid == _THREAD_FALLBACK_ID:
            if self.done or not self.awaiting_thread_fallback:
                return
            self.awaiting_thread_fallback = False
            if "error" in frame:
                if self.resumed:
                    raise PublicError("Codex 未能恢复原会话，请检查本机 Codex 的会话记录。")
                raise PublicError("Codex 未能启动本轮，请检查 CLI 版本、登录和配置。")
            self._on_thread_ready(frame["result"])
            return
        if rid == _CONTEXT_ID:
            if self.done or not self.awaiting_context:
                return
            self.awaiting_context = False
            if "error" in frame:
                self._record_degradation(
                    "context",
                    "此版本的 Codex 不支持随会话附带资料，改由模型调用 get_context 读取。",
                    "get_context",
                )
            self.send(id=3, method="turn/start", params=self.turn)
            return
        # Initialization, thread start/resume and turn start are sequential.
        # A duplicate reply must never submit another copy of the prompt.
        if (
            self.done
            or self.awaiting_thread_fallback
            or self.awaiting_context
            or type(rid) is not int
            or rid != self.startup_reply + 1
            or rid > 3
        ):
            return
        self.startup_reply = rid
        if "error" in frame:
            if (
                rid == 2
                and "developerInstructions" in self.thread
                and _is_unsupported_developer_instructions_error(frame["error"])
            ):
                self.thread.pop("developerInstructions", None)
                self.degraded_instructions = True
                self._record_degradation(
                    "developer_instructions",
                    "旧版 Codex 协议拒绝 developerInstructions，已降级为不传线程指令并保留原有配置。",
                    "retry_thread_without_developer_instructions",
                )
                self.awaiting_thread_fallback = True
                self.send(
                    id=_THREAD_FALLBACK_ID,
                    method="thread/resume" if self.resumed else "thread/start",
                    params=self.thread,
                )
                return
            if rid == 2 and self.resumed:
                raise PublicError("Codex 未能恢复原会话，请检查本机 Codex 的会话记录。")
            if rid == 3 and self.turn.get("serviceTierForTurn") == "priority":
                raise PublicError("ChatGPT 快速模式未能启动，请检查模型、账号或 Codex 版本，也可以切回标准速度。")
            raise PublicError("Codex 未能启动本轮，请检查 CLI 版本、登录和配置。")
        result = frame["result"]
        if rid == 1:
            if isinstance(result, dict):
                server_caps = result.get("capabilities")
                if isinstance(server_caps, dict) and not _capability(
                    server_caps,
                    "developerInstructions",
                    "developer_instructions",
                    default=True,
                ):
                    if "developerInstructions" in self.thread:
                        self.thread.pop("developerInstructions", None)
                        self.degraded_instructions = True
                        self._record_degradation(
                            "developer_instructions",
                            "服务端能力声明不支持 developerInstructions，已降级为不传线程指令。",
                            "omit_developer_instructions",
                        )
            self.send(method="initialized")
            self.send(
                id=2,
                method="thread/resume" if self.resumed else "thread/start",
                params=self.thread,
            )
        elif rid == 2:
            self._on_thread_ready(result)
        elif rid == 3:
            self.turn_id = result["turn"]["id"]
            if self.native:
                self.native.set_turn(self.turn_id, thread_id=self.stream.native)
            early, self.early = self.early, []
            for turn_id, event in early:
                if turn_id in (None, self.turn_id):
                    self.event(event)

    def show(self):
        head = next(iter(self.pending.values()), None)
        self.stream.emit({"type": "codexApproval", "card": head[0] if head else None})

    def request(self, rid, method, params):
        if self.stopping or rid in self.request_ids:
            return
        if method == "item/tool/requestUserInput" and not _capability(
            self.capabilities,
            "native_questions",
            "nativeQuestions",
            "user_input",
            "userInput",
            default=True,
        ):
            self._record_degradation(
                "native_questions",
                "当前能力配置未启用原生提问通道，已返回不支持错误。",
                "reject_native_question",
            )
            self.send(
                id=rid, error={"code": -32601, "message": "当前会话未启用原生提问通道。"}
            )
            return
        if self.native and method == "item/tool/requestUserInput":
            key = json.dumps([self.native.binding["attempt_id"], self.turn_id, params.get("callId") or rid])
            call_id = "native-" + uuid.uuid5(uuid.NAMESPACE_OID, key).hex
            self.native.receive_request(dict(id=rid, method=method, params=params),
                                        binding=dict(self.native.binding, call_id=call_id))
            return
        mapping = codex_approval.prepare(
            method, params, self.items.get(params.get("itemId"))
        )
        if not mapping:
            self.send(
                id=rid, error={"code": -32601, "message": "Liny 暂不支持这类交互。"}
            )
            return
        card, answers = mapping
        # A server request id is only unique within one connection. Use an opaque
        # one-shot id on disk so delayed replies never affect another approval.
        card["id"] = uuid.uuid4().hex
        self.request_ids.add(rid)
        self.pending[rid] = (card, answers)
        if len(self.pending) == 1:
            self.show()

    def _ask_native(self, request):
        # Only the event-loop thread writes to stdout or changes RPC state.
        cid = request["binding"]["call_id"]
        fields = {"id", "question", "options", "allow_free_text", "header"}
        rows = [{k: v for k, v in q.items() if k in fields} for q in request["args"]["questions"]]

        def wait_for_reply():
            try:
                import control_bridge
                with control_bridge.WorkerClient.from_env() as client:
                    receipt = client.request("ask_user", {"questions": rows}, call_id=cid, wait=0.5)
                    while receipt["status"] == "waiting" and cid in self.native.by_call_id and not self.done:
                        receipt = client.resume(cid, wait=0.5)
            except Exception:
                receipt = dict(status="error", error="原生提问通道已断开。")
            self.replies.put((cid, receipt))

        threading.Thread(target=wait_for_reply, name="codex-question", daemon=True).start()

    def decision(self):
        while self.native and not self.replies.empty():
            cid, reply = self.replies.get()
            if cid not in self.native.by_call_id:
                continue
            data = reply.get("result") or {}
            if reply["status"] in ("ok", "duplicate") and data.get("answers") and not data.get("pending_count"):
                answers = {key: ({"dismissed": True} if row.get("dismissed") else {"answer": row["answer"]})
                           for key, row in data["answers"].items()}
                self.native.submit_reply(dict(status="ok", call_id=cid, result={"answers": answers}), call_id=cid)
            if cid in self.native.by_call_id:
                self.native.cancel(call_id=cid, reason=str(reply.get("error") or "提问已取消。"))
                self.stream.emit(dict(type="question_closed", call_id=cid))
        if not self.pending:
            return
        rid = next(iter(self.pending))
        card, answers = self.pending[rid]
        file = self.work / ("decision-" + card["id"])
        if not file.is_file():
            return
        choice = json.loads(file.read_bytes())
        self.send(id=rid, result=answers[choice])
        del self.pending[rid]
        if choice == "cancel":
            self.stopping = True
            (self.work / "steer-open").unlink(missing_ok=True)
            self.pending.clear()
        self.show()

    def visible_message(self, item):
        return (
            isinstance(item, dict)
            and item.get("type") == "agentMessage"
            and not (self.consult and item.get("phase") == "commentary")
        )

    def event(self, frame):
        method = frame.get("method")
        if not method:
            self.response(frame)
            return
        if self.done:
            return
        params = frame.get("params") or {}
        thread_id = params.get("threadId", params.get("conversationId"))
        if thread_id is not None and thread_id != self.stream.native:
            return
        # Legacy approval requests and resolutions may omit both identifiers.
        if not thread_id and "id" not in frame and method != "serverRequest/resolved":
            return
        turn_id = params.get("turnId")
        if method in ("turn/started", "turn/completed"):
            if turn_id not in (None, params["turn"]["id"]):
                return
            turn_id = params["turn"]["id"]
        if not self.turn_id:
            # Resume can replay a whole older turn. Only the turn/start reply
            # identifies ours. Preserve the order of any early matching events.
            if method == "turn/started":
                self.early_turn = turn_id
                return
            # An unscoped resolution follows its requestId, even when an
            # unrelated replay was the last turn/started notification.
            if method != "serverRequest/resolved":
                turn_id = turn_id or self.early_turn
            if method == "turn/completed" and turn_id == self.early_turn:
                self.early_turn = None
            if turn_id or (self.early and method == "serverRequest/resolved"):
                self.early.append((turn_id, frame))
                return
        elif turn_id not in (None, self.turn_id):
            return
        if "id" in frame:
            if self.consult:
                # A side question has no interactive approval channel.
                raise PublicError("ChatGPT 需要额外操作才能回答，请切到 ChatGPT 继续。")
            self.request(frame["id"], method, params)
            return
        if method == "serverRequest/resolved":
            if self.native and (closed := self.native.resolve(params)):
                self.stream.emit(dict(type="question_closed", call_id=closed["call_id"]))
            rid = params.get("requestId")
            if self.pending.pop(rid, None):
                self.show()
            return
        if not self.turn_id:
            # A resume replays the previous turn's last token count before
            # turn/start is acknowledged. It must not be charged again.
            return
        elif method == "item/agentMessage/delta":
            if not self.consult:
                self.stream._delta(params["itemId"], params["delta"])
        elif method in ("item/started", "item/completed"):
            item = params["item"]
            done = method == "item/completed"
            if self.consult and (not done or not self.visible_message(item)):
                return
            if done:
                self.items.pop(item["id"], None)
            elif item["type"] in ("commandExecution", "fileChange"):
                self.items[item["id"]] = item
            self.stream.codex_item(item, done)
        elif method == "thread/tokenUsage/updated":
            # last is one model response. total includes previous resumed turns.
            usage = params["tokenUsage"]
            if usage.get("total"):
                total = json.dumps(usage["total"], sort_keys=True)
                if total in self.usage_totals:
                    return
                self.usage_totals.add(total)
            last = usage["last"]
            for key in (
                "inputTokens",
                "outputTokens",
                "cachedInputTokens",
                "cacheWriteInputTokens",
            ):
                self.usage[key] += last.get(key) or 0
        elif method == "turn/completed":
            turn = params["turn"]
            (self.work / "steer-open").unlink(missing_ok=True)
            if self.stopping and turn["status"] == "interrupted":
                # Same terminal state as Stop in the Liny run bar.
                (self.work / "cancel").touch()
                self.done = True
                return
            if turn["status"] != "completed":
                raise PublicError(
                    "Codex 本轮已中断。"
                    if turn["status"] == "interrupted"
                    else "Codex 本轮未完成，请检查模型、网络和账户用量。"
                )
            if self.pending:
                self.pending.clear()
                self.show()
            # Some servers omit item/completed or only send a prefix in
            # deltas. The stream deduplicates identical messages by item id.
            for item in turn.get("items") or ():
                if self.visible_message(item):
                    self.stream.codex_item(item, True)
            self.stream._complete(
                {
                    "duration_ms": turn.get("durationMs"),
                    "usage": {
                        "input_tokens": self.usage["inputTokens"],
                        "cached_input_tokens": self.usage["cachedInputTokens"],
                        "cache_write_input_tokens": self.usage["cacheWriteInputTokens"],
                        "output_tokens": self.usage["outputTokens"],
                    },
                }
            )
            self.done = True


def _drain_steer(session, fd, incoming, cancelled):
    """Only consume a reply already on the wire, never wait for a new one."""
    if not session.steering or session.steer_unsent:
        return
    os.set_blocking(fd, False)
    # Stop on an idle pipe, and bound both reads and parsing if it stays busy.
    reads_left = 4
    for _ in range(64):
        if cancelled():
            return
        while (end := incoming.find(b"\n")) < 0:
            if not reads_left:
                return
            reads_left -= 1
            try:
                chunk = os.read(fd, 65536)
            except OSError:  # Empty nonblocking pipe or closed connection.
                return
            if not chunk:
                return
            incoming.extend(chunk)
        line = incoming[:end]
        del incoming[: end + 1]
        try:
            reply = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if isinstance(reply, dict) and "method" not in reply and "id" in reply:
            session.response(reply)
            if not session.steering:
                return


def run(
    process,
    stream,
    workspace,
    stage,
    options,
    prompt="",
    images=(),
    cancelled=None,
    *,
    request=None,
):
    """Drain stdout even while waiting on a human or writing a large turn."""
    if cancelled is None:
        cancelled = lambda: False
    session = Session(
        stream, workspace, stage, options, prompt, images, request=request
    )
    incoming = bytearray()
    os.set_blocking(process.stdin.fileno(), False)
    with selectors.DefaultSelector() as reader:
        reader.register(process.stdout, selectors.EVENT_READ)
        writing = False
        while not session.done and not cancelled():
            session.decision()
            session.steer()
            if session.outgoing and not writing:
                reader.register(process.stdin, selectors.EVENT_WRITE)
                writing = True
            for key, _ in reader.select(0.08):
                if key.fileobj is process.stdin:
                    try:
                        count = os.write(key.fd, session.outgoing)
                    except BlockingIOError:
                        continue
                    if session.steer_unsent:
                        session.steer_unsent = max(0, session.steer_unsent - count)
                    del session.outgoing[:count]
                    if not session.outgoing:
                        reader.unregister(process.stdin)
                        writing = False
                    continue
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    raise PublicError("Codex 连接已断开，本轮未重复发送。")
                incoming.extend(chunk)
                while (end := incoming.find(b"\n")) >= 0:
                    line = incoming[:end]
                    del incoming[: end + 1]
                    if line.strip():
                        session.event(json.loads(line))
                    if cancelled():
                        return
                    if session.done:
                        return _drain_steer(session, key.fd, incoming, cancelled)
