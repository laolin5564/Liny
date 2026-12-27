"""Condense visible conversation history. Pure text work, no files and no models.

Only an explicit list of public fields is read. Private roles, tool logs,
acceptance output and model reasoning never reach a summary. Every excerpt says
which turn it came from, and who said it: the user, a model, or Liny itself.

Besides the documented role, text and provider, messages built by entries() may
carry a round number, a non-final status, a merge note and a guidance mark. The
"engine" role holds recorded facts, which only appear in condensed output.
"""

from __future__ import annotations

import json
import re
from collections import defaultdict, deque

import team_brief

FINISHED = ("done", "cancelled", "error")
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
MARKER = 24  # Upper bound for the omission marker inside an excerpt.

NOTICE = (
    "（部分旧消息已省略。节选均标明来源。用户更正以较新的为准，"
    "模型陈述未经核实，引擎记录为 Liny 保存的实际状态。）"
)
HEADINGS = ("开头的问题", "关键内容，按时间排列", "近期原文")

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
    latest = {}
    checks = row.get("verifications")
    for check in checks if isinstance(checks, list) else []:
        if isinstance(check, dict):
            command = str(check.get("command") or "")
            latest.pop(command, None)
            latest[command] = check
    for command, check in list(latest.items())[-3:]:
        state = CHECKS.get(check.get("state"), "状态未知")
        text = f"实际验收{state}，命令 {_line(command, row, 160) or '未记录'}"
        if check.get("exitCode") is not None:
            text += f"，退出码 {_line(str(check['exitCode']), row, 12)}"
        result.append((1, text))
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
    question = row.get("prompt") or ""
    if row.get("assignment"):
        question = "本轮分工：" + row["assignment"] + "\n" + question
    if question.strip():
        result.append({"role": "user", "text": question, **common})
    for block in row.get("blocks") or []:
        if not isinstance(block, dict):
            continue
        reply, merge = _reply(block, row)
        if reply is not None:
            provider = block.get("provider") or "codex"
            message = {"role": "assistant", "provider": provider, "text": reply, **common}
            if merge:
                message["merge"] = merge
                merges.append((1, f"{_title(provider)} 的改动：{merge}"))
            result.append(message)
            continue
        text = block.get("body")
        if not isinstance(text, str) or not text.strip():
            continue
        if block.get("kind") == "text":
            provider = row.get("provider") or "claude"
            result.append(
                {"role": "assistant", "provider": provider, "text": text, **common}
            )
        elif block.get("kind") == "steer" and block.get("state") == "sent":
            result.append({"role": "user", "kind": "steer", "text": text, **common})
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
    """Drop unknown roles, reasoning and credentials. Remember original positions."""
    result = []
    for number, message in enumerate(messages, 1):
        if not isinstance(message, dict) or message.get("role") not in (
            "user", "assistant", "engine",
        ):
            continue
        text = message.get("text")
        if not isinstance(text, str):
            continue
        if message["role"] == "assistant":
            text = visible_answer(text)
        text = redact(text)
        if text.strip():
            result.append({"number": number, **message, "text": text})
    return result


def _json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def _public(message):
    return {
        key: message[key]
        for key in ("role", "provider", "status", "merge")
        if message.get(key)
    }


def lines(messages):
    """The unabridged format: one JSON object per visible message."""
    return [
        _json({**_public(m), "text": m["text"]})
        for m in messages
        if m["role"] != "engine"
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


def _around(text, start, length):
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
                yield tier, label, _around(segment, hit.start(), POINT)
                break


def _points(messages):
    result = []
    for index, message in enumerate(messages):
        role, text = message["role"], message["text"]
        if role == "engine":
            hits = [(message.get("tier", 1), "引擎记录", text)]
        elif role == "assistant":
            hits = _signals(text, MODEL_RULES)
        elif message.get("kind") == "steer":
            flat = _flat(text)
            hit = _EXPLICIT.search(flat)
            start = hit.start() if hit else 0
            hits = [(0 if hit else 1, "已送达的引导", _around(flat, start, GUIDANCE))]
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
    spoken = [i for i, m in enumerate(messages) if m["role"] != "engine"]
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
    before any answer, so that a very long reply cannot push it out.
    """
    if budget <= 0:
        return ""
    messages = clean(messages)
    joined = "\n".join(lines(messages))
    if len(joined) <= budget:
        return joined
    users, spoken = _positions(messages)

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
        return _fitted(record, "节选", text, room, tail)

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
    recent, quoted = {}, {}
    opening = ""
    if len(users) > 1:
        opening, excerpt = quote(users[0], min(OPENING, room // 8), 0.2)
        if opening:
            quoted[users[0]] = excerpt
            left -= len(opening) + 1

    def keep(index, line, excerpt):
        nonlocal left
        if line:
            recent[index] = line
            quoted[index] = excerpt
            left -= len(line) + 1

    if users and users[-1] != spoken[-1]:
        keep(users[-1], *quote(users[-1], left // 3 - 1, 0.5))
    keep(spoken[-1], *quote(spoken[-1], left // 2 - 1, 0.75))
    # Spend space reclaimed from overlapping excerpts on earlier exchanges.
    points = list(_unquoted(points, quoted))
    left += reserved - sum(len(p["line"]) + 1 for p in points)
    misses = 0
    for index in reversed(spoken):
        if index in recent:
            continue
        line, _ = quote(index, left // 2 - 1)
        if line:
            if index in quoted:  # Upgrade an opening excerpt to the entire question.
                left += len(opening) + 1
                opening = ""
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

    sections = (
        [opening] if opening else [],
        [point["line"] for point in _unquoted(points, quoted)],
        [recent[index] for index in sorted(recent)],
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
    collected, sources = [], []
    for row in rows:
        items = entries(row, len(sources) + 1) if isinstance(row, dict) else []
        if items:
            collected += items
            sources.append(str(row.get("jid") or ""))
    messages = clean(collected)
    if not messages or budget <= 0:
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
        label, text = _speaker(messages[index]), _flat(messages[index]["text"])
        size -= len(label)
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
