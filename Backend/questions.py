"""Questions from a finished public answer. No provider, storage or dispatch dependencies."""

from __future__ import annotations

import hashlib
import json
import re


def guidance(turn: dict) -> str:
    if not isinstance(turn, dict) or turn.get("_parent"):
        return ""
    return (
        "能继续就直接做，不额外请示。仅当缺少用户决定或必要信息、无法继续时，"
        "在回复末尾按以下格式逐行提问，每行一个问题，可省略 options，不加代码围栏。\n"
        'LINY_QUESTION {"question":"...","options":["...","..."]}'
    )


_MARKER = re.compile(r" {0,3}LINY_QUESTION[ \t]+(.+)")
_FENCE = re.compile(r" {0,3}(`{3,}|~{3,})")
_EXAMPLE = re.compile(
    r"(?:示例|举例|例如|样例|引用|日志|命令输出|格式如下|\b(?:example|sample|log|output|quote))"
    r"(?:如下|为)?[：:\s]*$",
    re.I,
)


def _in_example(lines, stop):
    """A trailer inside an unclosed fence is still source text, even at EOF."""
    fence = previous = ""
    for i in range(stop):
        raw = lines[i]
        line = raw.strip()
        if not line:
            continue
        previous = line
        if fence:
            if line.startswith(fence) and not line.strip(fence[0]):
                fence = ""
        elif match := _FENCE.match(raw):
            fence = match[1]
    return bool(fence or _EXAMPLE.search(previous))


def _field(value):
    if not isinstance(value, str) or re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", value):
        return ""
    return value.strip()


def _parse(payload):
    try:
        item = json.loads(payload)
    except (ValueError, RecursionError):
        return None
    if not isinstance(item, dict):
        return None
    question = _field(item.get("question"))
    options = item.get("options", [])
    if question in ("", "...", "…") or not isinstance(options, list):
        return None
    choices = list(dict.fromkeys(_field(value) for value in options))
    return (question, choices) if "" not in choices else None


# For models that answer without the protocol, a question mark alone is never enough.
_REQUEST = re.compile(
    r"^(?:(?:请(?:问)?[你您]?(?:能否|可以|能)?|[你您]?(?:能否|可否|能不能)|(?:我|还)?需要[你您])"
    r"(?:提供|补充|告诉我|告知|给出|指定|选择|选定|上传|填写|明确)(?:一下)?"
    r"|(?:please|(?:can|could|would) you(?: please)?|i need you to)\s+"
    r"(?:provide|share|send|tell me|specify|choose|select|pick|upload|supply|clarify)\s+(?!if\b))",
    re.I,
)
_CHOICE = re.compile(
    r"^(?:(?:请(?:问|确认)|[你您](?:希望|想|要|偏好|倾向|选)|需要[你您]确认)"
    r".*(?:还是|或者|哪[个种项一套份条款])"
    r"|which\b.*\b(?:(?:do|would) you (?:want|prefer|choose|like)|should (?:i|we))\b"
    r"|(?:do you (?:want|prefer)|would you prefer|please confirm)\b.*\b(?:or|which)\b)",
    re.I,
)
_OFFER = re.compile(
    r"需要我|(?:是否|要不要|希望我|想让我)(?:现在|再|还要|还需要)?继续"
    r"|(?:if|whether) (?:you|i) (?:would like|want|need|should continue)\b"
    r"|(?:want|like) me to (?:continue|proceed)\b",
    re.I,
)


def _direct(raw):
    if raw.startswith(("    ", "\t")) or raw.lstrip().startswith((">", "`", "“", '"')):
        return None
    line = raw.strip()
    if "LINY_QUESTION" in line:
        return None
    last = re.split(r"(?<=[。！？])\s*(?=\S)|(?<=[.!?])\s+(?=\S)", line)[-1]
    if _OFFER.search(last):
        return None
    request = _REQUEST.match(last)
    if request and last[request.end() :].strip(" \t。？?!！."):
        return last, []
    if _CHOICE.match(last) and (
        last.endswith(("？", "?"))
        or last.lower().startswith(("请确认", "please confirm"))
    ):
        return last, []
    return None


def _trailer(lines, *, allow_plain=False):
    """Only the trailing marker rows, or one unambiguous last sentence."""
    rows = []
    for i in reversed(range(len(lines))):
        line = lines[i].rstrip("\r\n")
        if not line.strip():
            continue
        match = _MARKER.fullmatch(line)
        if match:
            rows.append((i, _parse(match[1])))
            continue
        if not rows and allow_plain:
            rows.append((i, _direct(line)))
        break
    if not any(item for _, item in rows) or _in_example(lines, rows[-1][0]):
        return []
    return [(i, item) for i, item in reversed(rows) if item]


def public_blocks(blocks):
    return [
        block for block in blocks
        if isinstance(block, dict)
        and block.get("kind") == "text"
        and block.get("role", "assistant") == "assistant"
        and not block.get("hidden")
        and block.get("state", "ok") == "ok"
        and isinstance(block.get("body"), str)
    ]


def extract(turn: dict) -> list[dict]:
    if (
        not isinstance(turn, dict)
        or turn.get("phase") != "done"
        or turn.get("_parent")
        or turn.get("error")
    ):
        return []
    jid, blocks = turn.get("jid"), turn.get("blocks")
    if not isinstance(jid, str) or not jid.strip() or not isinstance(blocks, list):
        return []
    text = "\n".join(block["body"] for block in public_blocks(blocks))
    return records(jid, _trailer(text.splitlines(), allow_plain=True))


def _grouped(rows):
    """Use the same first-seen question and option order on screen and in replies."""
    unique = {}
    for index, (question, choices) in rows:
        positions, options = unique.setdefault(question, ([], {}))
        positions.append(index)
        options.update(dict.fromkeys(choices))
    return unique


def records(jid, rows):
    results = []
    for question, (_, choices) in _grouped(rows).items():
        options = list(choices)
        identity = json.dumps([jid, question, options], separators=(",", ":")).encode()
        key = hashlib.sha256(identity).hexdigest()[:32]
        results.append({"id": key, "question": question, "options": options})
    return results


def _display_lines(lines):
    grouped = _grouped(_trailer(lines))
    for question, (positions, options) in grouped.items():
        index = positions[0]
        raw = lines[index]
        ending = raw[len(raw.rstrip("\r\n")) :]
        lines[index] = (ending or "\n").join(
            [question, *("• " + item for item in options)]
        ) + ending
        for duplicate in positions[1:]:
            lines[duplicate] = ""
    return bool(grouped)


def display_blocks(blocks):
    """Render the public trailer once, retaining block boundaries and earlier examples."""
    visible = public_blocks(blocks)
    if not any("LINY_QUESTION" in block["body"] for block in visible):
        return False
    lines, ends = [], []
    for block in visible:
        lines.extend(block["body"].splitlines(keepends=True))
        ends.append(len(lines))
    if not _display_lines(lines):
        return False
    offset = 0
    for block, end in zip(visible, ends):
        block["body"] = "".join(lines[offset:end])
        offset = end
    return True


def display_text(body: str) -> str:
    if not isinstance(body, str):
        return ""
    if "LINY_QUESTION" not in body:
        return body
    lines = body.splitlines(keepends=True)
    _display_lines(lines)
    return "".join(lines)


def reply_prompt(source: dict, question: dict, answer: str, *, others=()) -> str:
    def quote(value):
        return "\n".join("> " + line for line in value.splitlines())

    parts = [
        "请在原会话中根据这条答复继续处理下方指定的任务。即使已有更新消息，答复也只针对所列问题。",
        f"原任务 {source.get('jid', '')}\n"
        + quote(source.get("prompt") or "见原任务附件"),
    ]
    if source.get("assignment"):
        parts.append("原分工\n" + quote(source["assignment"]))
    for item, value in [(question, answer), *others]:
        parts.append(f"原问题 {item.get('id', '')}\n" + quote(item["question"]))
        if item.get("options"):
            parts.append(
                "原选项\n"
                + quote(
                    "\n".join(
                        f"{n}. {option}" for n, option in enumerate(item["options"], 1)
                    )
                )
            )
        parts.append("用户答复\n" + value.strip())
    return "\n\n".join(parts)
