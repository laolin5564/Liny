"""Condense visible conversation history. Pure text work, no files and no models.

Only an explicit list of public fields is read. Private roles, tool logs,
acceptance output, internal continuations, tool receipts, quoted references and
model reasoning never pose as user input. Every excerpt says which turn it came
from, and who said it: the user, a model, or Liny itself.

Besides the documented role, text and provider, messages built by entries() may
carry a round number, a non-final status, a merge note, sanitized attachments,
a source tag and a guidance mark. The "engine" role holds recorded facts, which
only appear in condensed output.
"""

from __future__ import annotations

import json
import re
from collections import defaultdict, deque

import team_brief

FINISHED = ("done", "cancelled", "error")
PUBLIC_ROLES = ("user", "assistant")
VISIBLE_ROLES = ("user", "assistant", "engine")
PRIVATE_ROLES = frozenset({"system", "developer", "thinking", "reasoning"})
INTERNAL_SOURCES = frozenset({
    "internal",
    "internal_continuation",
    "continuation",
    "auto_continuation",
    "goal_continuation",
    "goal_auto",
    "system_continuation",
    "system_retry",
    "delegation",
    "team_delegation",
    "assignment",
    "synthesis",
    "auto_synthesis",
    "relay",
    "review",
    "competition",
    "member_forward",
    "host_message",
    "crew_message",
    "internal_advance",
    "handover",
    "fallback",
    "retry",
    "auto_retry",
    "scheduler",
    "orchestrator",
})
TOOL_SOURCES = frozenset({
    "tool",
    "tool_result",
    "tool_receipt",
    "tool_output",
    "tool_call",
    "control",
    "control_receipt",
    "control_result",
    "function",
    "function_response",
})
REFERENCE_SOURCES = frozenset({
    "reference",
    "citation",
    "session_ref",
    "session_refs",
    "memory",
    "project_memory",
    "history",
    "quoted_history",
    "imported_history",
    "context",
    "task_context",
    "workspace_context",
    "workflow",
})
USER_SOURCES = frozenset({
    "user",
    "user_feedback",
    "user_input",
    "user_steer",
    "steer",
    "user_answer",
    "answer",
    "human",
})
ATTACHMENT_KINDS = {
    "image": "图片",
    "file": "文件",
    "reference": "项目文件",
}
UNFINISHED = {
    "cancelled": "本轮已停止，非最终结果",
    "error": "本轮执行失败，非最终结果",
}
LEGACY_CONFLICT = "未并入主持人的副本。"
CHECKS = {
    "passed": "通过",
    "failed": "未通过",
    "error": "未能完成",
    "cancelled": "已取消",
    "interrupted": "已中断",
    "running": "进行中",
}

POINT = 240  # One sentence with enough of its surroundings.
GUIDANCE = 480
ENDING = 1200
OPENING = 2200
MAX_POINTS = 6  # Per message and priority. A long list must not crowd out others.
MIN_DIGEST = 800
USER_WHOLE = 1200  # Encoded size of a request that is kept word for word.
USER_EXCERPT = 400  # Older, longer requests without a key point.
MARKER = 24  # Upper bound for the omission marker inside an excerpt.

NOTICE = (
    "（部分旧消息已省略。节选均标明来源。用户更正以较新的为准，"
    "模型陈述未经核实，引擎记录为 Liny 保存的实际状态。）"
)
HEADINGS = ("开头的问题", "关键内容，按时间排列", "较早原文，其间的答复有省略", "近期原文")

_EXPLICIT = re.compile(
    r"更正|纠正|说错|写错|记错|作废|不再(?:使用|采用|需要)|以[这此本][次条版]?为准|"
    r"correction|scratch that",
    re.I,
)
_REVISED = re.compile(
    r"改为|改成|改用|换成|换为|应为|应该是|而是|取消|撤回|撤销|为准|不对|instead|actually",
    re.I,
)
_DECIDED = re.compile(
    r"决定|确定|确认|必须|务必|不要|不得|禁止|不能|只能|要求|保留|约定|采用|同意|批准|"
    r"优先|记住|始终|一律|must|never|always|do not|don't",
    re.I,
)
_ONGOING = re.compile(
    r"进行中|未完成|尚未|还没|待办|待处理|待验证|待确认|待测试|下一步|剩余|接下来|阻塞|仍需|"
    r"TODO|FIXME|blocked|remaining|next step",
    re.I,
)
_TESTED = re.compile(r"测试|实测|验证|验收|编译|构建|用例|passed|failed", re.I)
_CHANGED = re.compile(
    r"已经?(?:修改|新增|删除|写入|实现|完成|修复|更新|创建|移除|合并|改)|"
    r"(?:修改|新增|删除|实现|修复|更新|创建|移除)了",
)
USER_RULES = (
    (0, "用户更正", _EXPLICIT),
    (1, "用户更正", _REVISED),
    (2, "用户决定", _DECIDED),
)
MODEL_RULES = (
    (3, "模型陈述的待办", _ONGOING),
    (3, "模型陈述的验证", _TESTED),
    (4, "模型陈述的变更", _CHANGED),
)

_SEGMENT = re.compile(r"[^\n。！？!?；;]+[。！？!?；;]*")
_FENCE = re.compile(r"```.*?```", re.DOTALL)
# A reply may discuss these tags. Remove them only where a model would emit them.
_THINKING = re.compile(
    r"(?:\A\s*|^[ \t]*)<(think|thinking|reasoning)>.*?(?:</\1>|\Z)"
    r"(?:[ \t]*<(think|thinking|reasoning)>.*?(?:</\2>|\Z))*",
    re.I | re.DOTALL | re.MULTILINE,
)
_TOKEN = re.compile(
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)"
    r"|(?<![A-Za-z0-9_-])(?:"
    r"[srp]k-(?=[A-Za-z_-]*[0-9])[A-Za-z0-9_-]{16,}"
    r"|gh[pousr]_[A-Za-z0-9]{20,}"
    r"|github_pat_[A-Za-z0-9_]{20,}"
    r"|xox[abprs]-[A-Za-z0-9-]{10,}"
    r"|AKIA[0-9A-Z]{16}"
    r"|AIza[A-Za-z0-9_-]{30,}"
    r"|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+)",
    re.DOTALL,
)
_VALUE = r"[A-Za-z0-9_@#$%^&*+/=.!~-]"
_ASSIGNED = re.compile(
    r"((?:api[_-]?key|access[_-]?token|auth[_-]?token|secret(?:[_-]?key)?|password|passwd|"
    r"密码|口令|密钥|令牌)[\"']?\s*(?:[:=：]|是|为)\s*[\"']?)"
    rf"(?={_VALUE}*[0-9]){_VALUE}{{6,}}(?!{_VALUE}|\()",
    re.I,
)
_BEARER = re.compile(r"(bearer\s+)[A-Za-z0-9._~+/=-]{16,}", re.I)
_LOGIN = re.compile(r"(://[^\s/:@]+:)[^\s/@]+(?=@)")
_LOCAL_PATH = re.compile(
    r"(?<![\w./-])/(?:Users|home|private|var|tmp)/[^\s，。；、：\"'）)]*"
)
HIDDEN = "[已隐去密钥]"


# Public fields of one stored turn


def redact(text):
    text = _TOKEN.sub(HIDDEN, text)
    for pattern in (_ASSIGNED, _BEARER, _LOGIN):
        text = pattern.sub(lambda hit: hit[1] + HIDDEN, text)
    return text


def _flat(text):
    return " ".join(text.split())


def _line(value, row, length):
    """Status text is a single line without credentials or local directories."""
    text = redact(str(value or ""))
    if row.get("project"):
        text = text.replace(str(row["project"]), "[项目]")
    text = _flat(_LOCAL_PATH.sub("[本机路径]", text))
    return text if len(text) <= length else text[: length - 1] + "…"


def _norm_tag(value):
    if not isinstance(value, str):
        return ""
    return value.strip().lower().replace("-", "_")


def _is_private(item):
    if not isinstance(item, dict):
        return True
    for key in (
        "hidden",
        "isHidden",
        "isPrivate",
        "isMeta",
        "isCompactSummary",
        "isSidechain",
        "isThinking",
        "isReasoning",
    ):
        if item.get(key):
            return True
    if item.get("isVisible") is False or item.get("isVisibleInTranscript") is False:
        return True
    if _norm_tag(item.get("visibility")) in ("private", "hidden"):
        return True
    return False


def _attachment_name(item, row=None):
    project = str(row.get("project") or "") if isinstance(row, dict) else ""
    if isinstance(item, str):
        raw = item
    elif isinstance(item, dict):
        raw = item.get("name")
        if not isinstance(raw, str) or not raw.strip():
            path = item.get("path")
            if isinstance(path, str) and path.strip():
                prefix = project.rstrip("/") + "/" if project else ""
                if prefix and path.startswith(prefix):
                    raw = path[len(prefix) :]
                elif not path.startswith(("/", "~")) and ".." not in path.split("/"):
                    raw = path
                else:
                    raw = path.rsplit("/", 1)[-1]
            else:
                raw = ""
    else:
        return ""
    if not isinstance(raw, str):
        return ""
    text = redact(raw)
    if project:
        text = text.replace(project, "[项目]")
    text = _flat(_LOCAL_PATH.sub("[本机路径]", text))
    return text if len(text) <= 80 else text[:79] + "…"


def _attachments(items, row=None):
    if not isinstance(items, list):
        return []
    result = []
    for item in items:
        if isinstance(item, dict):
            kind = _norm_tag(item.get("kind") or item.get("type"))
            if kind in ("image_url", "local_image", "input_image"):
                kind = "image"
            elif kind not in ATTACHMENT_KINDS:
                kind = "attachment"
            name = _attachment_name(item, row)
            entry = {"kind": kind}
            if name:
                entry["name"] = name
            result.append(entry)
        elif isinstance(item, str) and item.strip():
            name = _attachment_name(item, row)
            if name:
                result.append({"kind": "attachment", "name": name})
    return result


def _attachment_note(attachments):
    if not attachments:
        return ""
    parts = []
    for item in attachments[:6]:
        label = ATTACHMENT_KINDS.get(item.get("kind"), "附件")
        name = item.get("name")
        parts.append(f"{label} {name}" if name else label)
    more = f" 等 {len(attachments)} 项" if len(attachments) > 6 else ""
    return f"〔附件：{'、'.join(parts)}{more}〕"


def _classify(message):
    """Return (normalized_role, source_tag) for a message or context fragment."""
    if _is_private(message):
        return None, ""
    role = _norm_tag(message.get("role"))
    if role in PRIVATE_ROLES:
        return None, ""
    source = _norm_tag(
        message.get("source") or message.get("origin") or message.get("inputSource")
    )
    kind = _norm_tag(
        message.get("kind") or message.get("inputKind") or message.get("type")
    )
    if (
        role in TOOL_SOURCES
        or source in TOOL_SOURCES
        or kind in TOOL_SOURCES
        or message.get("tool_call_id")
        or message.get("tool_use_id")
        or (message.get("call_id") and message.get("status") and role != "assistant")
    ):
        return "tool", source or kind or role or "tool_receipt"
    if (
        role in REFERENCE_SOURCES
        or source in REFERENCE_SOURCES
        or kind in REFERENCE_SOURCES
    ):
        return "reference", source or kind or role or "reference"
    if role == "engine" or source == "engine":
        return "engine", source or "engine"
    if role == "assistant":
        if (
            message.get("internal") is True
            or message.get("isInternal") is True
            or _norm_tag(message.get("visibility")) == "internal"
        ):
            return "internal", source or kind or "internal"
        return "assistant", source or "assistant"
    if (
        role in INTERNAL_SOURCES
        or source in INTERNAL_SOURCES
        or kind in INTERNAL_SOURCES
        or message.get("internal") is True
        or message.get("isInternal") is True
        or _norm_tag(message.get("visibility")) == "internal"
    ):
        return "internal", source or kind or role or "internal"
    if role == "user":
        return "user", source or ("steer" if kind == "steer" else "user")
    return None, ""


def classify(message):
    """Identify the origin role: user, assistant, engine, internal, tool, reference, or None."""
    return _classify(message)[0]


def _turn_origin(row):
    """Identify the origin of a stored turn's prompt using metadata only."""
    source = _norm_tag(
        row.get("source") or row.get("origin") or row.get("inputSource")
    )
    kind = _norm_tag(row.get("inputKind") or row.get("turnKind") or row.get("kind"))
    if source in TOOL_SOURCES or kind in TOOL_SOURCES:
        return "tool", source or kind or "tool_receipt"
    if source in REFERENCE_SOURCES or kind in REFERENCE_SOURCES:
        return "reference", source or kind or "reference"
    if (
        source in INTERNAL_SOURCES
        or kind in INTERNAL_SOURCES
        or row.get("internal") is True
        or row.get("isInternal") is True
    ):
        return "internal", source or kind or "internal_continuation"
    if row.get("_parent"):
        return "internal", "subagent"
    if row.get("_goalOrigin") in ("auto_retry", "internal_advance"):
        return "internal", "goal_continuation"
    if row.get("_goalOrigin") == "user_feedback":
        return "user", "user_feedback"
    if source in USER_SOURCES or kind in USER_SOURCES:
        return "user", source or kind or "user"
    goal = row.get("goal")
    if isinstance(goal, dict):
        if goal.get("previousJID") or (isinstance(goal.get("round"), int) and goal["round"] > 1):
            return "internal", "goal_continuation"
    return "user", "user"


def turn_prompt(row):
    """Return the prompt's role, source and verbatim text for all history consumers."""
    role, source = _turn_origin(row)
    text = row.get("prompt")
    if role == "user" and source == "user_feedback" and isinstance(row.get("_goalFeedback"), str):
        text = row["_goalFeedback"]
    return role, source, text if isinstance(text, str) else ""


def steer_origin(block):
    if block.get("crewMessage"):
        return "internal", "crew_message"
    return _classify({**block, "role": "user"})


def _message_text(message):
    text = message.get("text")
    if isinstance(text, str):
        return text
    data = message.get("data")
    if isinstance(data, str):
        return data
    if isinstance(data, dict):
        for key in ("text", "summary", "excerpt", "detail", "message"):
            value = data.get(key)
            if isinstance(value, str):
                return value
    return ""


def _reply(block, row):
    """Return (reply, merge note) of a member that answered, else (None, "")."""
    if block.get("kind") not in ("consult", "subagent"):
        return None, ""
    detail, state = block.get("detail"), block.get("state")
    if not isinstance(detail, str):
        return None, ""
    note = ""
    if state == "error" and LEGACY_CONFLICT in detail:
        # Older cards reported a failed merge as a failed reply.
        detail, _, reason = detail.rpartition(LEGACY_CONFLICT)
        detail, note = detail.rstrip(), LEGACY_CONFLICT + reason
    elif state != "ok":
        return None, ""
    if block.get("mergeDetail"):
        note = block["mergeDetail"]
    elif block.get("mergeState") not in (None, "", "none"):
        note = note or f"合并状态 {block['mergeState']}"
    return (detail, _line(note, row, 300)) if detail.strip() else (None, "")


def check_facts(checks, project):
    """Summarize checks without copying project scripts or logs into model history."""
    latest = {}
    for check in checks if isinstance(checks, list) else []:
        if isinstance(check, dict):
            workflow = "workflowID" in check
            key = (workflow, str(check.get("workflowID" if workflow else "command") or ""))
            latest.pop(key, None)
            latest[key] = check
    scope = {"project": project}
    for (workflow, key), check in list(latest.items())[-3:]:
        state = CHECKS.get(check.get("state"), "状态未知")
        if workflow:
            text = f"项目工作流「{_line(check.get('workflowName') or key, scope, 160)}」{state}"
        else:
            text = f"实际验收{state}，命令 {_line(key, scope, 160) or '未记录'}"
        if check.get("exitCode") is not None:
            text += f"，退出码 {_line(str(check['exitCode']), scope, 12)}"
        yield 1, text


def _facts(row):
    """What Liny itself recorded, as (priority, text). Command output stays out."""
    result = []
    done = row["phase"] == "done"
    if row.get("interrupted"):
        result.append((1, "请求中断，保留了部分改动，非最终结果。"))
    goal = row.get("goal")
    if isinstance(goal, dict):
        result.append((1, f"持续目标第 {goal.get('round', 1)} 轮 · " + _line(goal.get("detail"), row, 240)))
    if not done:
        reason = _line(row.get("error"), row, 160)
        result.append(
            (1, UNFINISHED[row["phase"]] + (f"。原因：{reason}" if reason else ""))
        )
    result.extend(check_facts(row.get("verifications"), row.get("project")))
    groups = {}
    for rank, path, state, _ in team_brief._file_states(row):
        if done or rank != 1:  # An unfinished turn has no candidate to merge.
            groups.setdefault((rank, state), []).append(path)
    for (rank, state), paths in groups.items():
        names = "、".join(_line(path, row, 120) for path in paths[:8])
        more = f" 等 {len(paths)} 个文件" if len(paths) > 8 else ""
        result.append((1 if rank < 2 else 3, f"{state}：{names}{more}"))
    if row.get("mergeError"):
        result.append((1, "合并提示：" + _line(row["mergeError"], row, 200)))
    questions = row.get("questions")
    for item in questions if done and isinstance(questions, list) else []:
        if (
            isinstance(item, dict)
            and item.get("question")
            and not item.get("answer")
            and not item.get("dismissed")
        ):
            result.append((1, "仍待用户回答：" + _line(item["question"], row, 200)))
    return result


def entries(row, number):
    """Visible messages and recorded facts of one finished turn, in display order."""
    phase = row.get("phase")
    if phase not in FINISHED:
        return []
    common = {"round": number}
    if row.get("interrupted"):
        common["status"] = "请求中断，非最终结果"
    elif phase != "done":
        common["status"] = UNFINISHED[phase]
    result, merges = [], []
    origin_role, source_tag, question = turn_prompt(row)
    attachments = _attachments(row.get("attachments"), row)
    if question.strip() or (origin_role in ("user", "internal") and attachments):
        entry = {"role": origin_role, "text": question, **common}
        if origin_role != "user" or source_tag not in ("", "user"):
            entry["source"] = source_tag
        if attachments:
            entry["attachments"] = attachments
        result.append(entry)
    assignment = row.get("assignment")
    if isinstance(assignment, str) and assignment.strip():
        result.append(
            {
                "role": "internal",
                "source": "assignment",
                "text": "本轮分工：" + assignment,
                **common,
            }
        )
    seen_blocks = set()
    for block in row.get("blocks") or []:
        if _is_private(block):
            continue
        kind = _norm_tag(block.get("kind"))
        block_id = block.get("id")
        reply, merge = _reply(block, row)
        if reply is not None:
            provider = block.get("provider") or "codex"
            if isinstance(block_id, str) and block_id:
                sig = (block_id, kind, provider, block.get("state"), reply, merge)
                if sig in seen_blocks:
                    continue
                seen_blocks.add(sig)
            message = {"role": "assistant", "provider": provider, "text": reply, **common}
            if merge:
                message["merge"] = merge
                merges.append((1, f"{_title(provider)} 的改动：{merge}"))
            result.append(message)
            continue
        if kind in TOOL_SOURCES:
            continue
        text = block.get("body") if isinstance(block.get("body"), str) else ""
        if kind == "text":
            block_role = _norm_tag(block.get("role") or "assistant")
            if block_role != "assistant" or not text.strip():
                continue
            provider = row.get("provider") or "claude"
            if isinstance(block_id, str) and block_id:
                sig = (block_id, kind, provider, block.get("state"), text, "")
                if sig in seen_blocks:
                    continue
                seen_blocks.add(sig)
            result.append(
                {"role": "assistant", "provider": provider, "text": text, **common}
            )
        elif kind == "steer" and block.get("state") == "sent":
            steer_attachments = _attachments(block.get("attachments"), row)
            if not text.strip() and not steer_attachments:
                continue
            steer_role, steer_source = steer_origin(block)
            if steer_role is None:
                continue
            if isinstance(block_id, str) and block_id:
                sig = (
                    block_id,
                    kind,
                    steer_role,
                    steer_source,
                    text,
                    _json(steer_attachments) if steer_attachments else "",
                )
                if sig in seen_blocks:
                    continue
                seen_blocks.add(sig)
            entry = {"role": steer_role, "kind": "steer", "text": text, **common}
            if steer_role != "user":
                entry["source"] = steer_source or "internal_steer"
            if steer_attachments:
                entry["attachments"] = steer_attachments
            result.append(entry)
        elif kind in INTERNAL_SOURCES and text.strip():
            if isinstance(block_id, str) and block_id:
                sig = (block_id, kind, "internal", "", text, "")
                if sig in seen_blocks:
                    continue
                seen_blocks.add(sig)
            result.append({"role": "internal", "source": kind, "text": text, **common})
        elif kind in REFERENCE_SOURCES and text.strip():
            if isinstance(block_id, str) and block_id:
                sig = (block_id, kind, "reference", "", text, "")
                if sig in seen_blocks:
                    continue
                seen_blocks.add(sig)
            result.append({"role": "reference", "source": kind, "text": text, **common})
    if phase != "done" and not any(
        m["role"] == "assistant" and visible_answer(m["text"]).strip() for m in result
    ):
        return []
    result.extend(
        {"role": "engine", "tier": tier, "text": text, "round": number}
        for tier, text in [*_facts(row), *merges]
    )
    return result


# Messages and quotations


def visible_answer(text):
    """Keep the same assistant text in import receipts and quoted history."""
    if "<" not in text:
        return text
    visible = _THINKING.sub("", text)
    return text if visible == text else visible.lstrip()


def clean(messages):
    """Classify origins, drop private roles/reasoning/credentials, and dedupe replays."""
    result = []
    seen = set()
    for number, message in enumerate(messages, 1):
        role, source = _classify(message)
        if role is None:
            continue
        text = _message_text(message)
        attachments = _attachments(message.get("attachments"))
        if role == "assistant":
            text = visible_answer(text)
        text = redact(text)
        if not text.strip() and not (role in ("user", "internal") and attachments):
            continue
        mid = (
            message.get("id")
            or message.get("message_id")
            or message.get("uuid")
            or message.get("call_id")
        )
        if isinstance(mid, str) and mid:
            sig = (
                mid,
                role,
                source,
                message.get("provider") or "",
                text,
                _json(attachments) if attachments else "",
            )
            if sig in seen:
                continue
            seen.add(sig)
        cleaned = {"number": number, **message, "role": role, "text": text}
        if source and not cleaned.get("source"):
            cleaned["source"] = source
        if attachments:
            cleaned["attachments"] = attachments
        elif "attachments" in cleaned:
            cleaned.pop("attachments")
        result.append(cleaned)
    return result


def visible(messages):
    """Only real user and assistant messages, excluding internal, tool and reference entries."""
    return [m for m in clean(messages) if m["role"] in PUBLIC_ROLES]


def _json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def _public(message):
    out = {
        key: message[key]
        for key in ("role", "provider", "status", "merge")
        if message.get(key)
    }
    if message.get("attachments"):
        out["attachments"] = message["attachments"]
    return out


def lines(messages):
    """The unabridged format: one JSON object per visible user or assistant message."""
    return _visible_lines(clean(messages))


def _visible_lines(messages):
    return [
        _json({**_public(m), "text": m["text"]})
        for m in messages if m["role"] in PUBLIC_ROLES
    ]


def _source(message):
    if message.get("round"):
        return f"第 {message['round']} 轮"
    return f"第 {message['number']} 条"


def _title(provider):
    return team_brief.TITLES.get(provider, "智能体")


def _excerpt(text, size, tail):
    """Keep both ends. Requests start with the point, answers end with it."""
    if len(text) <= size:
        return text
    size = max(size - MARKER, 0)
    end = int(size * tail)
    return (
        text[: size - end]
        + f"……（省略约 {len(text) - size} 字）……"
        + (text[-end:] if end else "")
    )


def _fitted(record, key, text, room, tail=0.5):
    """Return the encoded line and the excerpt it covers, before JSON escaping."""
    size = min(len(text), max(room, 0))
    while size > MARKER or size == len(text):
        excerpt = _excerpt(text, size, tail)
        line = _json({**record, key: excerpt})
        if len(line) <= room:
            return line, _flat(excerpt)
        size = min(size - 1, size * room // len(line))
    return "", ""


def _ending(text):
    """A short closing paragraph usually holds the conclusion of a long answer."""
    text = text.rstrip()
    for separator in ("\n\n", "\n"):
        last = text.rsplit(separator, 1)[-1].strip()
        if len(last) <= ENDING:
            return last
    return ""


# Key points


def around(text, start, length):
    if len(text) <= length:
        return text
    begin = max(0, min(start - length // 4, len(text) - length))
    end = begin + length
    return ("…" if begin else "") + text[begin:end] + ("…" if end < len(text) else "")


def _signals(text, rules):
    segments = [s.strip() for s in _SEGMENT.findall(_FENCE.sub("\n", text))]
    segments = [s for s in segments if s]
    for index, segment in enumerate(segments):
        for tier, label, pattern in rules:
            hit = pattern.search(segment)
            if hit:
                if (
                    len(segment) < 16 and index + 1 < len(segments)
                    and segment[-1] not in "。！？!?；;"
                ):
                    segment += " " + segments[index + 1]  # A heading and its content.
                yield tier, label, around(segment, hit.start(), POINT)
                break


def _points(messages):
    result = []
    for index, message in enumerate(messages):
        role, text = message["role"], message["text"]
        if role not in VISIBLE_ROLES:
            continue
        if role == "engine":
            hits = [(message.get("tier", 1), "引擎记录", text)]
        elif role == "assistant":
            hits = _signals(text, MODEL_RULES)
        elif message.get("kind") == "steer":
            flat = _flat(text)
            hit = _EXPLICIT.search(flat)
            start = hit.start() if hit else 0
            hits = [(0 if hit else 1, "已送达的引导", around(flat, start, GUIDANCE))] if flat else []
            if len(flat) > GUIDANCE:
                hits.extend(_signals(text, USER_RULES))
        else:
            hits = _signals(text, USER_RULES)
        # A correction at the end of a list supersedes its earlier entries.
        # Keep the original position separately from the order used for budgeting.
        groups = defaultdict(lambda: deque(maxlen=MAX_POINTS))
        for position, (tier, label, excerpt) in enumerate(hits):
            group = groups[tier]
            if role == "user" or len(group) < MAX_POINTS:
                group.append((position, label, excerpt))
        for tier, group in groups.items():
            for offset, (position, label, excerpt) in enumerate(group):
                order = len(group) - 1 - offset if role == "user" else offset
                result.append(
                    dict(
                        role=role, index=index, tier=tier, order=order, position=position,
                        label=label, text=excerpt, message=message,
                    )
                )
    return result


def _choose(points, room, render):
    """Pick by importance, then recency, with a guaranteed share for each origin."""
    shares = {"user": room * 11 // 20, "engine": room // 4, "assistant": room // 5}
    # Deduplicate before ranking: the newest occurrence may be further down
    # its message. Identical claims by different providers are distinct.
    newest = {}
    last_message, origin = None, ""
    for point in points:
        message = point["message"]
        if message is not last_message:
            origin = _json(_public(message))
            last_message = message
        key = (origin, point["text"])
        previous = newest.get(key)
        if previous is None or (point["index"], point["position"]) > (
            previous["index"], previous["position"]
        ):
            newest[key] = point
    picked, waiting = [], []
    for point in sorted(newest.values(), key=lambda p: (p["tier"], p["order"], -p["index"])):
        point = {**point, "line": render(point)}
        cost = len(point["line"]) + 1
        if cost <= shares[point["role"]]:
            shares[point["role"]] -= cost
            room -= cost
            picked.append(point)
        else:
            waiting.append(point)
    for point in waiting:
        cost = len(point["line"]) + 1
        if cost <= room:
            room -= cost
            picked.append(point)
    return sorted(picked, key=lambda p: (p["index"], p["position"]))


def _point_json(point):
    message = point["message"]
    if point["role"] == "engine":
        return _json({"来源": _source(message), "引擎记录": point["text"]})
    return _json(
        {**_public(message), "来源": _source(message), "类别": point["label"], "节选": point["text"]}
    )


def _positions(messages):
    # Guidance is a key point of its own and must not replace the turn's request.
    users = [
        i for i, m in enumerate(messages)
        if m["role"] == "user" and m.get("kind") != "steer"
    ]
    spoken = [i for i, m in enumerate(messages) if m["role"] in PUBLIC_ROLES]
    return users, spoken


def _unquoted(points, quoted):
    """Only remove points covered by the same message. None means a full quote."""
    for point in points:
        index = point["index"]
        if index in quoted:
            excerpt = quoted[index]
            if excerpt is None or _flat(point["text"].strip("…")) in excerpt:
                continue
        yield point


def compact(messages, budget):
    """Quote everything if it fits, else the goal, key points and recent messages.

    The result never exceeds budget characters. The latest request is reserved
    before any answer, so that a very long reply cannot push it out. Earlier
    user messages come next: they are short, and only the user can restate them.
    """
    if budget <= 0:
        return ""
    messages = clean(messages)
    joined = "\n".join(_visible_lines(messages))
    if len(joined) <= budget:
        return joined
    users, spoken = _positions(messages)
    if not spoken:
        return ""

    def quote(index, room, tail=None):
        message = messages[index]
        record = {**_public(message), "来源": _source(message)}
        text = message["text"]
        if len(text) <= room:
            whole = _json({**record, "text": text})
            if len(whole) <= room:
                return whole, None
        if tail is None:
            return "", ""
        if text:
            line, excerpt = _fitted(record, "节选", text, room, tail)
            if line:
                return line, excerpt
            if "attachments" in record:
                trimmed = {k: v for k, v in record.items() if k != "attachments"}
                return _fitted(trimmed, "节选", text, room, tail)
        return "", ""

    if budget < MIN_DIGEST:
        if users and users[-1] != spoken[-1]:
            request, _ = quote(users[-1], budget // 2, 0.5)
            if request:
                answer, _ = quote(spoken[-1], budget - len(request) - 1, 0.75)
                return request + ("\n" + answer if answer else "")
        return quote(spoken[-1], budget, 0.75)[0]
    room = budget - len(NOTICE) - 1 - sum(len(title) + 1 for title in HEADINGS)
    points = _choose(_points(messages), room * 2 // 5, _point_json)
    reserved = sum(len(point["line"]) + 1 for point in points)
    left = room - reserved
    recent, quoted, excerpts = {}, {}, {}

    def shorten(index, size, tail):
        nonlocal left
        line, excerpt = quote(index, size, tail)
        if line:
            excerpts[index] = line
            quoted[index] = excerpt
            left -= len(line) + 1

    if len(users) > 1:
        shorten(users[0], min(OPENING, room // 8), 0.2)

    def keep(index, line, excerpt):
        nonlocal left
        if line:
            recent[index] = line
            quoted[index] = excerpt
            left -= len(line) + 1

    if users and users[-1] != spoken[-1]:
        keep(users[-1], *quote(users[-1], left // 3 - 1, 0.5))
    keep(spoken[-1], *quote(spoken[-1], left // 2 - 1, 0.75))
    # Replies are far longer than requests. Without a share of their own, the
    # user's words from earlier rounds disappear unless they match a key point.
    floor = left - left // 2
    covered = {point["index"] for point in points}
    for index in reversed(spoken):
        if messages[index]["role"] != "user" or index in recent:
            continue
        line, _ = quote(index, min(USER_WHOLE, left - floor - 1))
        if line:
            if index in excerpts:
                left += len(excerpts.pop(index)) + 1
            keep(index, line, None)
        elif index not in quoted and index not in covered:
            shorten(index, min(USER_EXCERPT, left - floor - 1), 0.5)
    # Spend space reclaimed from overlapping excerpts on earlier exchanges.
    points = list(_unquoted(points, quoted))
    left += reserved - sum(len(p["line"]) + 1 for p in points)
    misses = 0
    for index in reversed(spoken):
        if index in recent:
            continue
        line, _ = quote(index, left // 2 - 1)
        if line:
            if index in excerpts:  # Upgrade an excerpt to the entire question.
                left += len(excerpts.pop(index)) + 1
            keep(index, line, None)
            continue
        if index in quoted:
            continue
        # Only the conclusion of an oversized message. Older ones stay reachable.
        message = messages[index]
        ending = _ending(message["text"])
        if ending:
            line = _json(
                {**_public(message), "来源": _source(message), "结尾节选": ending}
            )
            if len(line) < left // 2:
                keep(index, line, _flat(ending))
        misses += 1
        if misses == 3:
            break

    opening = excerpts.pop(users[0], "") if users else ""
    kept = {**excerpts, **recent}
    # The unbroken run of messages up to the latest one.
    start = len(spoken)
    while start and spoken[start - 1] in kept:
        start -= 1
    first = spoken[start] if start < len(spoken) else len(messages)
    sections = (
        [opening] if opening else [],
        [point["line"] for point in _unquoted(points, quoted)],
        [kept[index] for index in sorted(kept) if index < first],
        [kept[index] for index in sorted(kept) if index >= first],
    )
    parts = [NOTICE]
    for title, content in zip(HEADINGS, sections, strict=True):
        if content:
            parts += [title, *content]
    return "\n".join(parts)


def _speaker(message):
    who = "用户" if message["role"] == "user" else _title(message.get("provider"))
    status = f"（{message['status']}）" if message.get("status") else ""
    return f"- {_source(message)} · {who}{status}："


def _point_text(point):
    if point["role"] == "engine":
        return f"- {_source(point['message'])}：{point['text']}"
    return _speaker(point["message"]) + _flat(point["text"])


def brief(rows, budget=6000):
    """Readable progress of one conversation. Round N is the Nth item of sources."""
    deduped = []
    positions = {}
    for row in rows:
        if not isinstance(row, dict):
            continue
        jid = row.get("jid")
        if isinstance(jid, str) and jid:
            if jid in positions:
                deduped[positions[jid]] = row
                continue
            positions[jid] = len(deduped)
        deduped.append(row)
    collected, sources = [], []
    for row in deduped:
        items = entries(row, len(sources) + 1)
        if any(item.get("role") in VISIBLE_ROLES for item in items):
            collected += items
            sources.append(str(row.get("jid") or ""))
    messages = clean(collected)
    if not any(m["role"] in VISIBLE_ROLES for m in messages) or budget <= 0:
        return {"summary": "", "sources": []}
    users, _ = _positions(messages)
    answers = [i for i, m in enumerate(messages) if m["role"] == "assistant"]
    header = f"会话进展，共 {len(sources)} 轮。轮次与来源列表的顺序一致。"
    titles = (
        "最初目标",
        "用户更正、决定与已送达的引导，以较新的为准",
        "模型陈述，未经引擎核实",
        "引擎记录的合并与实际验收状态",
        "最近的要求与答复",
    )
    room = budget - len(header) - 1 - sum(len(title) + 2 for title in titles)
    quoted = {}

    def quote(index, size, tail):
        message = messages[index]
        label = _speaker(message)
        body = _flat(message["text"])
        note = _attachment_note(message.get("attachments"))
        text = f"{body} {note}".strip() if note else body
        size -= len(label)
        if not text:
            return []
        if len(text) > size and size <= MARKER:
            return []
        excerpt = _excerpt(text, size, tail)
        quoted[index] = None if len(text) <= size else excerpt
        return [label + excerpt]

    goal = quote(users[0], room // 6, 0.2) if len(users) > 1 else []
    latest = quote(users[-1], room // 5, 0.5) if users else []
    if answers:
        latest += quote(answers[-1], room // 5, 0.75)
        if users and answers[-1] < users[-1]:
            latest.reverse()
    left = room - sum(len(line) + 1 for line in goal + latest)
    points = _choose(_unquoted(_points(messages), quoted), left, _point_text)
    sections = (
        goal,
        *([p["line"] for p in points if p["role"] == role]
          for role in ("user", "assistant", "engine")),
        latest,
    )
    parts = [header]
    for title, content in zip(titles, sections, strict=True):
        if content:
            parts += ["\n" + title, *content]
    return {"summary": "\n".join(parts)[:budget], "sources": sources}
