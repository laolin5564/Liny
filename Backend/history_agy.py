"""Read Antigravity conversation history by actual role, content type, and source.

Prefers structured per-conversation transcripts when present and falls back to
legacy FTS search chunks without guessing or stripping prefixes from user text.
Never modifies, creates sidecars for, or writes to any native store files.
"""

from __future__ import annotations

import errno
import json
import os
import re
import sqlite3
import stat
from contextlib import ExitStack, closing
from pathlib import Path
from urllib.parse import unquote, urlsplit
from uuid import UUID

_STORES = ("antigravity-cli", "antigravity", "antigravity-ide")
_TRANSCRIPT_FILES = ("transcript_full.jsonl", "transcript.jsonl")
_QUERY = """
    SELECT chunk_index, chunk_first_step, chunk_last_step,
           user_step_byte_offsets, CAST(user_body AS BLOB),
           agent_step_byte_offsets, CAST(agent_body AS BLOB)
    FROM conversations_fts
    WHERE conversation_id=? AND chunk_index>=0
    ORDER BY chunk_index
"""

# Source / role / type mappings for structured Antigravity transcripts.
USER_TYPES = frozenset(
    {
        "user_input",
        "user_message",
        "usermessage",
        "user",
        "human",
        "user_steer",
    }
)
ASSISTANT_TYPES = frozenset(
    {
        "planner_response",
        "agent_response",
        "agent_message",
        "agentmessage",
        "assistant_message",
        "assistant",
        "model_response",
        "response",
    }
)
WRAPPER_TYPES = frozenset(
    {
        "message",
        "chat_message",
        "response_item",
        "step_update",
    }
)

USER_ROLES = frozenset({"user", "human"})
ASSISTANT_ROLES = frozenset({"assistant", "model", "agent", "planner"})

USER_SOURCES = frozenset(
    {
        "user_explicit",
        "user",
        "human",
        "user_input",
        "user_steer",
        "steer",
        "client_user",
    }
)
ASSISTANT_SOURCES = frozenset(
    {
        "model",
        "assistant",
        "agent",
        "planner",
        "llm",
    }
)

_USER_TEXT_PART_TYPES = frozenset({"", "text", "input_text", "user_text"})
_ATTACHMENT_USER_SOURCES = USER_SOURCES | frozenset(
    {"user_uploaded", "upload", "local_file", "attachment"}
)
_ATTACHMENT_ALLOWED_SOURCES = _ATTACHMENT_USER_SOURCES | ASSISTANT_SOURCES
_ASSISTANT_TEXT_PART_TYPES = frozenset(
    {"", "text", "output_text", "assistant_text", "response_text"}
)
_ATTACHMENT_KINDS = {
    "image": "image",
    "input_image": "image",
    "local_image": "image",
    "localimage": "image",
    "image_url": "image",
    "image_file": "image",
    "file": "file",
    "input_file": "file",
    "document": "file",
    "attachment": "file",
    "pdf": "file",
    "reference": "reference",
    "file_reference": "reference",
    "workspace_file": "reference",
    "audio": "audio",
    "input_audio": "audio",
    "video": "video",
    "media": "file",
}

_HIDDEN_TRUE_KEYS = (
    "hidden",
    "isHidden",
    "is_hidden",
    "isMeta",
    "is_meta",
    "isSynthetic",
    "is_synthetic",
    "isSidechain",
    "is_sidechain",
    "isInternal",
    "is_internal",
    "internal",
    "synthetic",
    "ephemeral",
    "isCompactSummary",
    "is_compact_summary",
    "thought",
    "isThought",
    "is_thought",
)
_HIDDEN_FALSE_KEYS = (
    "visible",
    "isVisible",
    "is_visible",
    "isVisibleInTranscript",
    "is_visible_in_transcript",
)
_HIDDEN_VISIBILITIES = frozenset({"private", "internal", "hidden", "system"})
_ALLOWED_PHASES = frozenset({"", "final", "final_answer", "finalanswer", "commentary"})
_ALLOWED_CHANNELS = frozenset({"", "final", "commentary", "public", "visible"})
_ALLOWED_RECIPIENTS = frozenset({"", "all", "user"})
_SOURCE_KEYS = (
    "source",
    "origin",
    "author",
    "sender",
    "message_source",
    "messageSource",
    "input_source",
    "inputSource",
)
_CONV_ID_KEYS = (
    "conversation_id",
    "conversationId",
    "session_id",
    "sessionId",
)
_EVENT_ID_KEYS = (
    "event_id",
    "eventId",
    "message_id",
    "messageId",
    "item_id",
    "itemId",
    "uuid",
    "id",
)
_INCOMPLETE_STATUSES = frozenset(
    {"running", "streaming", "in_progress", "inprogress", "pending", "partial"}
)
_LEGACY_CONTROL_ROLES_OR_TYPES = frozenset(
    {
        "system",
        "developer",
        "tool",
        "tool_use",
        "tool_call",
        "tool_result",
        "tool_output",
        "thinking",
        "reasoning",
        "analysis",
        "function_call",
        "function_response",
    }
)

_BINARY = re.compile(
    r"data:[^,\s]*;base64,[a-z0-9+/=_-]+|"
    r"^(?:[a-z0-9+/]{64,76}\r?\n){3,}[a-z0-9+/=]*|[a-z0-9+/=_-]{256,}",
    re.IGNORECASE | re.MULTILINE | re.ASCII,
)
_DATA_URI_MIME = re.compile(r"^data:([^;,\s]+);base64,", re.IGNORECASE)
_SURROGATE = re.compile(r"[\ud800-\udfff]")

# Antigravity runtime envelope in structured USER_INPUT records when followed
# exclusively by runtime metadata blocks.
_RUNTIME_META_BLOCK = (
    r"<(?P<mtag>ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|EPHEMERAL_MESSAGE)>"
    r".*?</(?P=mtag)>"
)
_USER_REQUEST_ENVELOPE = re.compile(
    r"\A<USER_REQUEST>\r?\n(?P<body>.*?)\r?\n?</USER_REQUEST>"
    r"(?:\s*" + _RUNTIME_META_BLOCK + r")+\s*\Z",
    re.DOTALL,
)

# Only for legacy untyped FTS agent_body rows that lack structured metadata.
_LEGACY_AGENT_TAG_FRAME = re.compile(
    r"\A<(?P<tag>think(?:ing)?|thoughts?|reasoning|analysis|system|developer|"
    r"tool(?:_call|_result)?|function_call)(?:\s[^>]*)?>(?:.*</(?P=tag)>\s*|\Z|[^<]*)\Z",
    re.IGNORECASE | re.DOTALL,
)
_LEGACY_AGENT_CHANNEL = re.compile(r"\A<\|(?:channel|im_start)\|>", re.IGNORECASE)


def _integer(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _norm(value) -> str:
    return value.strip().lower() if isinstance(value, str) else ""


def _sanitize_text(text: str) -> str:
    if not isinstance(text, str):
        return ""
    text = text.rstrip()
    if not text:
        return ""
    if not text.isascii():
        text = _SURROGATE.sub("\ufffd", text)
    return _BINARY.sub("〔已省略编码数据〕", text)


def _unwrap_user_request(text: str) -> str:
    match = _USER_REQUEST_ENVELOPE.match(text)
    if match:
        return match.group("body")
    return text


def _is_hidden(obj: dict) -> bool:
    for key in _HIDDEN_TRUE_KEYS:
        if obj.get(key):
            return True
    for key in _HIDDEN_FALSE_KEYS:
        if obj.get(key) is False:
            return True
    if _norm(obj.get("visibility")) in _HIDDEN_VISIBILITIES:
        return True
    if _norm(obj.get("phase")) not in _ALLOWED_PHASES:
        return True
    if _norm(obj.get("channel")) not in _ALLOWED_CHANNELS:
        return True
    if _norm(obj.get("recipient")) not in _ALLOWED_RECIPIENTS:
        return True
    for key in (
        "parent_tool_use_id",
        "parentToolUseId",
        "toolUseResult",
        "tool_use_result",
        "agentId",
        "agent_id",
    ):
        if obj.get(key):
            return True
    return False


def _collect_sources(*objs: dict) -> list[str]:
    result = []
    for obj in objs:
        for key in _SOURCE_KEYS:
            value = obj.get(key)
            if isinstance(value, str) and value.strip():
                result.append(_norm(value))
    return result


def _role_from_name(value: str) -> str | None:
    if value in USER_ROLES:
        return "user"
    if value in ASSISTANT_ROLES:
        return "assistant"
    return None


def _kind_from_mime(mime: str, fallback: str) -> str:
    lower = _norm(mime)
    if lower.startswith("image/"):
        return "image"
    if lower.startswith("audio/"):
        return "audio"
    if lower.startswith("video/"):
        return "video"
    return fallback


def _safe_path(value) -> tuple[str, str]:
    """Return (path, mime_from_data_uri). Never expose raw base64 data URIs."""
    if not isinstance(value, str):
        return "", ""
    value = value.strip()
    if not value or "\0" in value:
        return "", ""
    match = _DATA_URI_MIME.match(value)
    if match:
        return "", match.group(1).lower()
    if value.lower().startswith("data:"):
        return "", ""
    try:
        parsed = urlsplit(value)
        if parsed.scheme == "file" and parsed.netloc.lower() in ("", "localhost"):
            decoded = unquote(parsed.path, errors="strict")
            if decoded and "\0" not in decoded:
                return decoded, ""
    except ValueError:
        pass
    return value, ""


def _normalize_attachment(raw, default_kind: str = "file") -> dict | None:
    if isinstance(raw, str):
        path, mime = _safe_path(raw)
        if not path and not mime:
            return None
        kind = _kind_from_mime(mime, default_kind)
        item = {"kind": kind}
        if path:
            name = Path(path).name
            if name:
                item["name"] = name
            item["path"] = path
        if mime:
            item["mimeType"] = mime
        return item

    if not isinstance(raw, dict) or _is_hidden(raw):
        return None
    sources = _collect_sources(raw)
    if sources and not all(s in _ATTACHMENT_ALLOWED_SOURCES for s in sources):
        return None

    raw_kind = _norm(raw.get("kind") or raw.get("type"))
    kind = _ATTACHMENT_KINDS.get(raw_kind, default_kind)

    mime = ""
    for key in ("mimeType", "mime_type", "media_type", "mediaType"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            mime = val.strip().lower()
            break

    path = ""
    for key in ("path", "file_path", "filePath", "local_path", "localPath", "uri", "file_uri", "fileUri", "url"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            candidate, uri_mime = _safe_path(val)
            if uri_mime and not mime:
                mime = uri_mime
            if candidate:
                path = candidate
                break

    for nested_key in ("source", "inline_data", "inlineData", "file_data", "fileData", "image_url", "imageUrl", "file"):
        nested = raw.get(nested_key)
        if isinstance(nested, dict):
            for key in ("mimeType", "mime_type", "media_type", "mediaType"):
                val = nested.get(key)
                if isinstance(val, str) and val.strip() and not mime:
                    mime = val.strip().lower()
            for key in ("path", "file_path", "filePath", "uri", "file_uri", "fileUri", "url"):
                val = nested.get(key)
                if isinstance(val, str) and val.strip():
                    candidate, uri_mime = _safe_path(val)
                    if uri_mime and not mime:
                        mime = uri_mime
                    if candidate and not path:
                        path = candidate

    name = ""
    for key in ("name", "filename", "fileName", "title", "display_name", "displayName"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            name = val.strip()
            break
    if not name and path and "://" not in path:
        candidate_name = Path(path).name
        if candidate_name:
            name = candidate_name

    kind = _kind_from_mime(mime, kind)
    if not (name or path or mime or raw_kind in _ATTACHMENT_KINDS):
        return None

    item = {"kind": kind}
    if name:
        item["name"] = name
    if path:
        item["path"] = path
    if mime:
        item["mimeType"] = mime
    return item


def _attachment_key(item: dict) -> tuple:
    return (
        item.get("kind", ""),
        item.get("name", ""),
        item.get("path", ""),
        item.get("mimeType", ""),
    )


def _dedup_attachments(items: list[dict]) -> list[dict]:
    seen = set()
    result = []
    for item in items:
        key = _attachment_key(item)
        if key not in seen:
            seen.add(key)
            result.append(item)
    return result


def _part_allowed_for_role(role: str, part: dict, *, is_attachment: bool = False) -> bool:
    if _is_hidden(part):
        return False
    part_role = _norm(part.get("role"))
    if part_role:
        mapped = _role_from_name(part_role)
        if mapped != role:
            return False
    sources = _collect_sources(part)
    if sources:
        if is_attachment:
            allowed = _ATTACHMENT_USER_SOURCES if role == "user" else ASSISTANT_SOURCES
        else:
            allowed = USER_SOURCES if role == "user" else ASSISTANT_SOURCES
        if not all(s in allowed for s in sources):
            return False
    return True


def _extract_parts(role: str, parts: list, event_type: str) -> tuple[str, list[dict]]:
    text_types = _USER_TEXT_PART_TYPES if role == "user" else _ASSISTANT_TEXT_PART_TYPES
    texts = []
    attachments = []
    for part in parts:
        if isinstance(part, str):
            body = _unwrap_user_request(part) if role == "user" and event_type == "user_input" else part
            cleaned = _sanitize_text(body)
            if cleaned:
                texts.append(cleaned)
            continue
        if not isinstance(part, dict):
            continue
        ptype = _norm(part.get("type") or part.get("kind"))
        is_att = ptype in _ATTACHMENT_KINDS or any(
            k in part for k in ("inline_data", "inlineData", "file_data", "fileData", "image_url", "imageUrl")
        )
        if not _part_allowed_for_role(role, part, is_attachment=is_att):
            continue
        if is_att:
            att = _normalize_attachment(part, _ATTACHMENT_KINDS.get(ptype, "file"))
            if att:
                attachments.append(att)
            continue
        if ptype in text_types:
            raw_text = part.get("text")
            if not isinstance(raw_text, str) and ptype in ("text", "input_text", "output_text", "user_text", "assistant_text", "response_text"):
                raw_text = part.get("content")
            if isinstance(raw_text, str):
                body = (
                    _unwrap_user_request(raw_text)
                    if role == "user" and event_type == "user_input"
                    else raw_text
                )
                cleaned = _sanitize_text(body)
                if cleaned:
                    texts.append(cleaned)
    return "\n\n".join(texts), attachments


def _extract_content(role: str, entry: dict, msg: dict, event_type: str) -> tuple[str, list[dict]]:
    candidates = (
        ("content", "parts", "blocks", "text", "prompt")
        if role == "user"
        else ("response", "content", "parts", "blocks", "text")
    )
    payload = None
    for container in (msg, entry):
        for key in candidates:
            value = container.get(key)
            if value not in (None, "", []):
                payload = value
                break
        if payload is not None:
            break

    text = ""
    attachments: list[dict] = []
    if isinstance(payload, str):
        body = _unwrap_user_request(payload) if role == "user" and event_type == "user_input" else payload
        text = _sanitize_text(body)
    elif isinstance(payload, list):
        text, attachments = _extract_parts(role, payload, event_type)
    elif isinstance(payload, dict) and _part_allowed_for_role(role, payload):
        nested_parts = payload.get("parts") or payload.get("blocks")
        if isinstance(nested_parts, list):
            text, attachments = _extract_parts(role, nested_parts, event_type)
        elif isinstance(payload.get("text"), str):
            body = (
                _unwrap_user_request(payload["text"])
                if role == "user" and event_type == "user_input"
                else payload["text"]
            )
            text = _sanitize_text(body)
        if isinstance(payload.get("attachments"), list):
            for item in payload["attachments"]:
                att = _normalize_attachment(item, "file")
                if att:
                    attachments.append(att)

    for container in (entry, msg):
        for field, default_kind in (
            ("attachments", "file"),
            ("images", "image"),
            ("files", "file"),
            ("media", "file"),
        ):
            extra = container.get(field)
            if isinstance(extra, list):
                for item in extra:
                    att = _normalize_attachment(item, default_kind)
                    if att:
                        attachments.append(att)

    return text, _dedup_attachments(attachments)


def _classify_entry(entry: dict, native: str) -> tuple[str, str, str, dict] | None:
    """Return (role, logical_source, event_type, msg) if visible, else None."""
    msg = entry.get("message") if isinstance(entry.get("message"), dict) else {}
    if _is_hidden(entry) or (msg and _is_hidden(msg)):
        return None

    for container in (entry, msg):
        for key in _CONV_ID_KEYS:
            cid = container.get(key)
            if cid not in (None, ""):
                if not isinstance(cid, str) or cid.strip().lower() != native:
                    return None

    # Synthetic model markers and command/tool result envelopes are internal.
    for container in (entry, msg):
        if _norm(container.get("model")) == "<synthetic>":
            return None
        if any(
            container.get(k)
            for k in ("tool_use_id", "tool_call_id", "toolUseId", "toolCallId")
        ):
            return None
    if "exit_code" in entry or "exitCode" in entry:
        return None

    primary_type = _norm(entry.get("type") or entry.get("event") or entry.get("kind"))
    step_type = _norm(entry.get("step_type") or entry.get("stepType"))
    event_type = step_type or primary_type
    inner_type = _norm(msg.get("type"))

    roles: list[str] = []
    for candidate_type in (primary_type, step_type):
        if not candidate_type or candidate_type in WRAPPER_TYPES:
            continue
        if candidate_type in USER_TYPES:
            roles.append("user")
        elif candidate_type in ASSISTANT_TYPES:
            roles.append("assistant")
        else:
            return None

    if inner_type and inner_type not in WRAPPER_TYPES:
        if inner_type in USER_TYPES:
            roles.append("user")
        elif inner_type in ASSISTANT_TYPES:
            roles.append("assistant")
        else:
            return None

    for raw_role in (entry.get("role"), msg.get("role")):
        norm_role = _norm(raw_role)
        if norm_role:
            mapped = _role_from_name(norm_role)
            if mapped is None:
                return None
            roles.append(mapped)

    if not roles or len(set(roles)) != 1:
        return None
    role = roles[0]

    sources = _collect_sources(entry, msg)
    if sources:
        allowed = USER_SOURCES if role == "user" else ASSISTANT_SOURCES
        if not all(s in allowed for s in sources):
            return None
        logical_source = sources[0]
    else:
        logical_source = "legacy_untyped"

    return role, logical_source, event_type, msg


def _event_id(entry: dict, msg: dict) -> str | None:
    for container in (entry, msg):
        for key in _EVENT_ID_KEYS:
            value = container.get(key)
            if isinstance(value, str) and value.strip():
                return value.strip()
    return None


def _completeness(entry: dict, text: str, attachments: list[dict]) -> tuple:
    status = _norm(entry.get("status") or entry.get("state"))
    is_done = status not in _INCOMPLETE_STATUSES
    not_truncated = not bool(entry.get("truncated_fields") or entry.get("truncated"))
    return (is_done, not_truncated, len(text), len(attachments))


def _parse_transcript_stream(stream, native: str, origin: str) -> tuple[bool, list[dict]]:
    """Parse one JSONL transcript. Returns (had_valid_objects, records)."""
    had_valid = False
    slots: list[dict] = []
    by_step: dict[tuple[str, int], int] = {}
    by_id: dict[tuple[str, str], int] = {}
    last_step = -1

    for seq, raw_line in enumerate(stream):
        if not raw_line or not raw_line.strip():
            continue
        try:
            entry = json.loads(raw_line)
        except (ValueError, UnicodeError, RecursionError):
            continue
        if not isinstance(entry, dict):
            continue
        had_valid = True

        classified = _classify_entry(entry, native)
        if classified is None:
            continue
        role, logical_source, event_type, msg = classified
        text, attachments = _extract_content(role, entry, msg, event_type)
        if not text and not attachments:
            continue

        raw_step = entry.get("step_index")
        if raw_step is None:
            raw_step = entry.get("stepIndex")
        step = raw_step if _integer(raw_step) and raw_step >= 0 else None
        if step is not None:
            last_step = max(last_step, step)
        eid = _event_id(entry, msg)
        rank = _completeness(entry, text, attachments)

        existing = None
        if step is not None and (role, step) in by_step:
            existing = by_step[(role, step)]
        if existing is None and eid is not None and (role, eid) in by_id:
            existing = by_id[(role, eid)]

        record = {
            "role": role,
            "text": text,
            "source": logical_source,
            "origin": origin,
        }
        if step is not None:
            record["step"] = step
        if attachments:
            record["attachments"] = attachments

        if existing is not None:
            slot = slots[existing]
            if rank > slot["rank"]:
                merged = _dedup_attachments(
                    attachments if attachments else slot["record"].get("attachments", [])
                )
                if merged:
                    record["attachments"] = merged
                if step is None and "step" in slot["record"]:
                    record["step"] = slot["record"]["step"]
                slot["record"] = record
                slot["rank"] = rank
            elif attachments:
                merged = _dedup_attachments(
                    [*slot["record"].get("attachments", []), *attachments]
                )
                if merged:
                    slot["record"]["attachments"] = merged
            if step is not None:
                by_step.setdefault((role, step), existing)
            if eid is not None:
                by_id.setdefault((role, eid), existing)
            continue

        index = len(slots)
        sort_key = (step if step is not None else last_step, 0 if step is not None else 1, seq)
        slots.append({"record": record, "rank": rank, "sort_key": sort_key})
        if step is not None:
            by_step[(role, step)] = index
        if eid is not None:
            by_id[(role, eid)] = index

    ordered = sorted(slots, key=lambda item: item["sort_key"])
    return had_valid, [slot["record"] for slot in ordered]


def _open_regular_nofollow(base: Path, parts: tuple[str, ...]):
    """Open a regular file relative to base, refusing symlinks at every segment."""
    stack = ExitStack()
    try:
        flags = os.O_RDONLY | os.O_NOFOLLOW
        directory = os.open(base, flags | os.O_DIRECTORY)
        stack.callback(os.close, directory)
        for part in parts[:-1]:
            directory = os.open(part, flags | os.O_DIRECTORY, dir_fd=directory)
            stack.callback(os.close, directory)
        fd = os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=directory)
        stack.callback(os.close, fd)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            stack.close()
            return None
        stream = stack.enter_context(os.fdopen(fd, "rb", closefd=False))
        return stack, stream
    except OSError as exc:
        stack.close()
        if exc.errno in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR, errno.EACCES, errno.EPERM):
            return None
        return None


def _read_transcript(root: Path, native: str) -> list[dict] | None:
    """Return records from the first authoritative structured transcript, or None."""
    for name in _STORES:
        for filename in _TRANSCRIPT_FILES:
            opened = _open_regular_nofollow(
                root, (name, "brain", native, ".system_generated", "logs", filename)
            )
            if opened is None:
                continue
            stack, stream = opened
            with stack:
                origin = "transcript_full" if filename == "transcript_full.jsonl" else "transcript"
                had_valid, records = _parse_transcript_stream(stream, native, origin)
            if had_valid:
                return records
    return None


def _is_legacy_agent_control_frame(text: str) -> bool:
    stripped = text.strip()
    if not stripped:
        return True
    if _LEGACY_AGENT_CHANNEL.match(stripped) or _LEGACY_AGENT_TAG_FRAME.match(stripped):
        return True
    if stripped[0] in "{[":
        try:
            parsed = json.loads(stripped)
        except (ValueError, RecursionError):
            return False
        items = parsed if isinstance(parsed, list) else [parsed]
        if items and all(isinstance(item, dict) for item in items):
            return all(
                _norm(item.get("role")) in _LEGACY_CONTROL_ROLES_OR_TYPES
                or _norm(item.get("type")) in _LEGACY_CONTROL_ROLES_OR_TYPES
                for item in items
            )
    return False


def _visible_fts(role: str, text: str) -> str:
    # Legacy FTS chunks have no per-message source metadata. Never guess or
    # strip prefixes from user text; only drop standalone control frames on the
    # assistant side.
    if role == "assistant" and _is_legacy_agent_control_frame(text):
        return ""
    return _sanitize_text(text)


def _parts(offsets, body):
    """Each JSON pair is an absolute step ID and a byte offset within one role."""
    points = json.loads(offsets) if offsets else []
    if not isinstance(points, list) or bool(points) != bool(body):
        raise ValueError
    previous = start = -1
    for pair in points:
        if not isinstance(pair, list) or len(pair) != 2:
            raise ValueError
        step, offset = pair
        if not _integer(step) or not _integer(offset):
            raise ValueError
        if step <= previous or not start < offset < len(body):
            raise ValueError
        if start >= 0:
            yield previous, body[start:offset].decode("utf-8")
        elif offset:
            raise ValueError
        previous, start = step, offset
    if start >= 0:
        yield previous, body[start:].decode("utf-8")


def _messages_fts(rows) -> list[dict]:
    result = []
    last_step = -1
    expected_chunk = 0
    seen_chunks: dict[int, tuple] = {}
    for row in rows:
        chunk, first, last, u_offsets, user, a_offsets, agent = row
        if not all(_integer(n) for n in (chunk, first, last)):
            raise ValueError
        if chunk in seen_chunks:
            if seen_chunks[chunk] == row:
                continue
            raise ValueError
        if chunk != expected_chunk or first <= last_step or last < first:
            raise ValueError
        seen_chunks[chunk] = row
        expected_chunk += 1
        steps = {}
        for role, offsets, body in (
            ("user", u_offsets, user),
            ("assistant", a_offsets, agent),
        ):
            for step, text in _parts(offsets, body):
                if not first <= step <= last or step in steps:
                    raise ValueError
                steps[step] = role, text
        if first not in steps or last not in steps:
            raise ValueError
        for step in sorted(steps):
            role, raw = steps[step]
            if text := _visible_fts(role, raw):
                result.append(
                    {
                        "role": role,
                        "text": text,
                        "source": "legacy_fts",
                        "origin": "fts",
                        "step": step,
                    }
                )
        last_step = last
    return result


def _read_fts(root: Path, native: str) -> list[dict]:
    for name in _STORES:
        path = root / name / "conversation_summaries.db"
        try:
            if not path.is_file() or path.resolve(strict=True) != path:
                continue
            if any(
                path.with_suffix(".db" + s).is_symlink()
                for s in ("-wal", "-shm", "-journal")
            ):
                continue
            uri = path.as_uri() + "?mode=ro"
            if not path.with_suffix(".db-wal").exists():
                uri += "&immutable=1"
            with closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as db:
                db.execute("PRAGMA query_only=ON")
                db.execute("PRAGMA trusted_schema=OFF")
                rows = db.execute(_QUERY, (native,)).fetchall()
        except (OSError, RuntimeError, sqlite3.Error):
            continue
        if rows:
            try:
                return _messages_fts(rows)
            except (ValueError, TypeError, RecursionError):
                # Grouping the two role bodies separately would invent chronology.
                return []
    return []


def read_records(home: Path, native: str) -> list[dict]:
    """Read visible messages with explicit source/origin metadata."""
    try:
        if not isinstance(native, str) or str(UUID(native)) != native:
            return []
        root = home.resolve(strict=True) / ".gemini"
        if not root.is_dir() or root.is_symlink():
            return []
    except (ValueError, OSError, RuntimeError):
        return []

    records = _read_transcript(root, native)
    if records is not None:
        return records
    return _read_fts(root, native)


def read(home: Path, native: str) -> list[dict]:
    """Reconstruct only unambiguous, visible messages for a canonical UUID."""
    result = []
    for record in read_records(home, native):
        item = {"role": record["role"], "text": record["text"]}
        if "attachments" in record:
            item["attachments"] = record["attachments"]
        result.append(item)
    return result
