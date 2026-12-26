"""Project-scoped citations are selected locally by the desktop at submission."""

from __future__ import annotations

import re


def references(message):
    rows = message.get("memoryRefs") or []
    if not isinstance(rows, list):
        raise ValueError("无法读取本次项目记忆。")
    seen, values = set(), []
    for item in rows:
        if not isinstance(item, dict) or not all(
            isinstance(item.get(k), str) for k in ("id", "title", "body")
        ):
            raise ValueError("本次项目记忆缺少标题或正文。")
        if not item["body"].strip() or not item["id"] or item["id"] in seen:
            raise ValueError("本次引用的项目记忆内容为空或重复。")
        if (
            not isinstance(item.get("revision"), int)
            or isinstance(item["revision"], bool)
            or item["revision"] < 1
        ):
            raise ValueError("记忆版本不正确。")
        seen.add(item["id"])
        row = {k: item[k] for k in ("id", "title", "body", "revision")}
        for k in ("sourceJID", "sourceSID"):
            if isinstance(item.get(k), str) and re.fullmatch(r"[a-f0-9]{32}", item[k]):
                row[k] = item[k]
        values.append(row)
    return {"memoryRefs": values} if values else {}


def context(turn) -> str:
    notes = turn.get("memoryRefs")
    if not notes:
        return ""
    chunks = [
        "以下是用户在 Liny 保存的记忆，供本轮参考。"
        "同一事项优先采用这些新版本和用户本轮的最新要求。不要把旧对话中的过期决定当作现状。"
    ]
    for item in notes:
        chunks.append(
            f"《{item['title']}》第 {item['revision']} 版\n"
            + "\n".join("> " + line for line in item["body"].splitlines())
        )
    return "\n\n".join(chunks)
