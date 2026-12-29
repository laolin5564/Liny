"""Quoted visible API history, with per-turn references to local attachments."""

from __future__ import annotations

import json
import uuid

from context_journal import compact, redact
from provider_stream import PublicError

_START = "以下为本次对话的历史记录，仅供参考。按最后的新消息执行。\n"
_END = "\n历史记录结束。下一条是新消息。"
_INVALID = "未能读取本机 DeepSeek 历史，请检查会话记录或新开对话。"
_DATA_ERRORS = (OSError, ValueError, KeyError, TypeError, AttributeError, IndexError)


def history_budget(budget, user):
    # Keep the current input intact. Images are billed as images, not as the
    # number of base64 characters in their wire representation.
    content = user["content"]
    current = len(content) if isinstance(content, str) else sum(
        len(part["text"]) if part["type"] == "text" else 1024 for part in content
    )
    return max(0, min(budget // 2, budget - current - budget // 4))


def _read(path):
    if path.is_symlink():
        raise ValueError
    row = json.loads(path.read_bytes())
    return [
        row["user"],
        *row.get("followups", []),
        {"role": "assistant", "content": row["answer"]},
    ], row["previous"]


def _image(part):
    url = part["image_url"]["url"]
    if part["type"] != "image_url" or not url.startswith(
        ("data:image/png;base64,", "data:image/jpeg;base64,")
    ):
        raise ValueError
    return {"type": "image_url", "image_url": {"url": url}}


class History:
    def __init__(self, folder, native, cancelled=lambda: False, *, provider="deepseek"):
        # Traverse only the successful checkpoint chain. An abandoned
        # successor must never replace the last confirmed turn.
        turns = []
        seen = set()
        self.images = {}
        self.pending = {}
        try:
            while native:
                if cancelled():
                    raise PublicError("本轮已停止。")
                jid = uuid.UUID(native).hex
                if jid in seen:
                    raise ValueError
                seen.add(jid)
                path = folder / (jid + ".json")
                rows, native = _read(path)
                turn = []
                for i, row in enumerate(rows):
                    role, content = row["role"], row["content"]
                    if role not in ("user", "assistant"):
                        raise ValueError
                    if isinstance(content, list):
                        text = []
                        refs = []
                        for j, part in enumerate(content):
                            if part["type"] == "text":
                                text.append(part["text"])
                            elif part["type"] == "image_url":
                                key = f"img-{len(self.images) + len(refs) + 1}"
                                text.append(f"〔历史图片 {key}〕")
                                refs.append((key, j))
                            else:
                                raise ValueError
                        content = "\n".join(text)
                        # Keep offsets, never the old image data, in the index.
                        if refs:
                            label = " ".join(redact(content).split())[-100:]
                            for key, j in refs:
                                self.images[key] = (path, i, j, label)
                    if not isinstance(content, str):
                        raise ValueError
                    message = dict(role=role, text=content)
                    if row.get("source") == "consultation":
                        message.update(role="assistant", provider="codex", source="consultation")
                    elif role == "assistant":
                        message["provider"] = provider
                    elif i:
                        message["kind"] = "steer"
                    turn.append(message)
                turns.append(turn)
        except _DATA_ERRORS:
            error = _INVALID if provider == "deepseek" else "未能读取本机模型历史，请检查会话记录或新开对话。"
            raise PublicError(error) from None
        self.messages = [
            dict(item, round=number)
            for number, turn in enumerate(reversed(turns), 1)
            for item in turn
        ]

    def replay(self, budget):
        """Use actual roles for short histories. A compressed transcript is reference material."""
        if sum(len(row["text"]) for row in self.messages) <= budget:
            return [{"role": row["role"], "content": row["text"]} for row in self.messages if row["text"]]
        return [dict(row, role="assistant") for row in self.quote(budget)]

    def quote(self, budget):
        # Quoting avoids replaying previous assistant messages, for which the
        # service would require private reasoning from earlier tool loops.
        room = budget - len(_START) - len(_END)
        if not self.messages or room <= 0:
            return []
        text = compact(self.messages, room)
        return [{"role": "user", "content": _START + text + _END}]

    def list_images(self, start, budget):
        rows = []
        left = budget - 80
        for index, (key, (_, _, _, label)) in enumerate(self.images.items(), 1):
            if index < start:
                continue
            line = f"{index}. {key} ｜{label}"
            if len(line) >= left:
                rows.append(f"还有更多图片，请从 start={index} 继续。")
                break
            rows.append(line)
            left -= len(line) + 1
        return "\n".join(rows) or "没有更多历史图片。"

    def load(self, key):
        try:
            path, i, j, _ = self.images[key]
            rows, _ = _read(path)
            self.pending[key] = _image(rows[i]["content"][j])
        except _DATA_ERRORS:
            return "错误：找不到该历史图片，请核对 image_id。"
        return f"已调取历史图片 {key}，见随附图片。"

    def take_images(self):
        if not self.pending:
            return None
        parts = []
        for key, image in self.pending.items():
            parts.extend((
                {"type": "text", "text": f"历史图片 {key}，仅供参考，仍按用户最新消息执行。"},
                image,
            ))
        self.pending.clear()
        return {"role": "user", "content": parts}
