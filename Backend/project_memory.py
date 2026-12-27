"""Project-scoped citations are selected locally by the desktop at submission."""

from __future__ import annotations

import re

_SOURCE_ID = re.compile(r"[a-f0-9]{32}")
_SENTENCE_END = re.compile(r"[。？！；]")
# Swift counts grapheme clusters. Only infer a shortened title at a character
# boundary we can reproduce, keeping ambiguous hand-written titles intact.
_PLAIN_TITLE = re.compile(r"[\t -~\u3000-\u301f\u3400-\u4dbf\u4e00-\u9fff\uff01-\uff60]+")


def references(message):
    """Freeze just this submission. The same ID can appear in other projects or revisions."""
    rows = message.get("memoryRefs")
    if not rows:
        return {}
    if not isinstance(rows, list):
        raise ValueError("无法读取本次项目记忆。")
    seen, values = set(), []
    for item in rows:
        if not isinstance(item, dict):
            raise ValueError("本次项目记忆缺少标题或正文。")
        key, title, body = item.get("id"), item.get("title"), item.get("body")
        if not isinstance(key, str) or not isinstance(title, str) or not isinstance(body, str):
            raise ValueError("本次项目记忆缺少标题或正文。")
        if not key or key in seen or not body or body.isspace():
            raise ValueError("本次引用的项目记忆内容为空或重复。")
        revision = item.get("revision")
        if not isinstance(revision, int) or isinstance(revision, bool) or revision < 1:
            raise ValueError("记忆版本不正确。")
        seen.add(key)
        row = {"id": key, "title": title, "body": body, "revision": revision}
        for k in ("sourceJID", "sourceSID"):
            source = item.get(k)
            if isinstance(source, str) and _SOURCE_ID.fullmatch(source):
                row[k] = source
        values.append(row)
    return {"memoryRefs": values}


def _heading(title: str, body: str) -> str:
    """Match MemoryReference.displayHeading without changing the stored title."""
    if not title or title == body:
        return ""
    # String.shortened uses at most 46 characters of the first sentence.
    if len(title) <= 46 and body.startswith(title[0]):
        prefix = body[:47].replace("\n", " ")
        end = _SENTENCE_END.search(prefix)
        if end and end.start() >= 4:
            prefix = prefix[:end.start()]
        if title == prefix[:46] and _PLAIN_TITLE.fullmatch(prefix):
            return ""
    return f"《{title}》"


def context(turn) -> str:
    notes = turn.get("memoryRefs")
    if not notes:
        return ""
    chunks = [
        "以下是用户在 Liny 保存的记忆，供本轮参考。"
        "同一事项优先采用这些新版本和用户本轮的最新要求。不要把旧对话中的过期决定当作现状。"
    ]
    for item in notes:
        body = item["body"]
        heading = _heading(item["title"], body)
        quoted = "\n> ".join(body.splitlines())
        chunks.append(f"{heading}第 {item['revision']} 版\n> {quoted}")
    return "\n\n".join(chunks)
