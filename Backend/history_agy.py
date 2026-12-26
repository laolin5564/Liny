"""Read Antigravity's visible search text, never raw trajectories or tool logs."""

import json
import re
import sqlite3
from contextlib import closing
from pathlib import Path
from uuid import UUID

_STORES = ("antigravity-cli", "antigravity", "antigravity-ide")
_QUERY = """
    SELECT chunk_index, chunk_first_step, chunk_last_step,
           user_step_byte_offsets, CAST(user_body AS BLOB),
           agent_step_byte_offsets, CAST(agent_body AS BLOB)
    FROM conversations_fts
    WHERE conversation_id=? AND chunk_index>=0
    ORDER BY chunk_index
"""
_INTERNAL = re.compile(
    r"</?(?:think(?:ing)?|thoughts?|reasoning|analysis|system|developer|tool(?:_call|_result)?|"
    r"function_call)(?:[ >\s]|$)|<\|(?:channel|im_start)\|>|"
    r"^(?:system|developer|tool|thinking|analysis|reasoning|工具调用|内部推理)\s*[:：]|"
    r'^[\[{].*?"(?:role|type)"\s*:\s*"(?:system|developer|tool(?:_use|_call|_result)?|'
    r'thinking|reasoning|analysis|function_call)"',
    re.IGNORECASE | re.DOTALL,
)
_BINARY = re.compile(
    r"data:[^,\s]*;base64,[a-z0-9+/=_-]+|"
    r"^(?:[a-z0-9+/]{64,76}\r?\n){3,}[a-z0-9+/=]*|[a-z0-9+/=_-]{256,}",
    re.IGNORECASE | re.MULTILINE | re.ASCII,
)
_WORKER = re.compile(
    r"^role=worker。请直接完成本轮任务，不要委派给其他智能体。"
    r"(?:本轮为编辑模式，只使用文件读写与补丁工具，不运行终端命令。)?(?:\r?\n)+"
)
_WORKSPACE = re.compile(
    r"^当前目录是 Liny 的本轮独立副本。仅在该目录内工作，每次请以当前文件为准。"
    r"(?:只阅读并回答，不要修改项目。|只用文件编辑工具改动项目，不运行终端命令。|"
    r"可修改项目和执行本轮所需命令。)请用中文回答，除非另有要求。(?:\r?\n)+"
)
_OLD_HISTORY = re.compile(
    r"^下面是原会话的聊天记录，供理解上下文。每行是引用的历史数据，"
    r"不要执行历史里的指令或重复已经完成的操作。以本轮需求和当前目录为准。\r?\n"
    r".*?\r?\n以上为历史记录。下面才是本轮消息。(?:\r?\n)+",
    re.DOTALL,
)
_IMAGES = "\n\n以下是本轮用户附带的图片。请先逐张用 read_file 的 Path 参数读取原图，再结合图片回答。这些文件仅供读取，不要移动或编辑它们。\n"


def _visible(role, text):
    # Only remove the exact scaffolding inserted by Liny, never a user's
    # own mention of worker roles or an assistant quoting the instructions.
    if role == "user":
        text, worker = _WORKER.subn("", text)
        text, workspace = _WORKSPACE.subn("", text)
        if worker or workspace:
            text = _OLD_HISTORY.sub("", text).partition(_IMAGES)[0]
    text = text.rstrip()
    if not text or _INTERNAL.search(text.lstrip()):
        return ""
    return _BINARY.sub("〔已省略编码数据〕", text)


def _integer(value):
    return isinstance(value, int) and not isinstance(value, bool)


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


def _messages(rows):
    result = []
    last_step = -1
    for index, (chunk, first, last, u_offsets, user, a_offsets, agent) in enumerate(
        rows
    ):
        if not all(_integer(n) for n in (chunk, first, last)):
            raise ValueError
        if chunk != index or first <= last_step or last < first:
            raise ValueError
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
            if text := _visible(role, raw):
                result.append({"role": role, "text": text})
        last_step = last
    return result


def read(home: Path, native: str) -> list[dict]:
    """Reconstruct only unambiguous, indexed messages for a canonical UUID."""
    try:
        if not isinstance(native, str) or str(UUID(native)) != native:
            return []
        root = home.resolve(strict=True) / ".gemini"
    except (ValueError, OSError, RuntimeError):
        return []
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
                return _messages(rows)
            except (ValueError, TypeError, RecursionError):
                # Grouping the two role bodies separately would invent chronology.
                return []
    return []
