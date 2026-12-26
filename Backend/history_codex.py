"""Visible text from a single local Codex thread, never the tool/trace stream."""

import errno
import json
import os
import re
import sqlite3
import stat
from contextlib import ExitStack, closing
from pathlib import Path
from uuid import UUID

_PREFIX = re.compile(
    r"^(?:#\s*AGENTS\.md instructions[^\n]*\s*)?"
    r"<(instructions|environment_context|permissions|user_instructions|collaboration_mode)"
    r"\b[^>]*>.*?</\1>\s*",
    re.S | re.I,
)
_REPLY = re.compile(
    r"<send_user_message_question_reply>(.*?)</send_user_message_question_reply>", re.S
)


def _database(root, prefix):
    candidates = []
    for path in root.glob(f"{prefix}_*.sqlite"):
        version = path.stem.removeprefix(prefix + "_")
        if version.isdigit() and path.is_file():
            candidates.append((int(version), path))
    if not candidates:
        return None
    path = max(candidates)[1]
    for suffix in ("", "-wal", "-shm", "-journal"):
        if path.with_name(path.name + suffix).is_symlink():
            raise ValueError("Codex 索引路径无效。")
    uri = path.as_uri() + "?mode=ro"
    if not path.with_suffix(".sqlite-wal").exists():
        uri += "&immutable=1"
    db = sqlite3.connect(uri, uri=True, timeout=1)
    db.execute("PRAGMA query_only=ON")
    db.execute("PRAGMA trusted_schema=OFF")
    return db


def _visible(row):
    return (
        row.get("phase") in (None, "commentary", "final_answer", "finalAnswer", "final")
        and row.get("channel") in (None, "commentary", "final")
        and row.get("recipient") in (None, "all")
        and row.get("visible") is not False
        and row.get("role") in (None, "user", "assistant")
        and not any(
            row.get(k)
            for k in (
                "hidden",
                "isMeta",
                "is_meta",
                "isSynthetic",
                "isSidechain",
                "is_internal",
            )
        )
    )


def _reply(match):
    try:
        items = json.loads(match.group(1))
    except (ValueError, RecursionError):
        return ""
    if isinstance(items, dict):
        items = [items]
    if not isinstance(items, list):
        return ""
    pairs = []
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("answer"), str):
            continue
        answer = item["answer"].strip()
        question = item.get("question")
        if answer:
            pairs.append(
                f"{question.strip()}\n{answer}" if isinstance(question, str) else answer
            )
    return "\n\n".join(pairs)


def _clean(role, text):
    if not isinstance(text, str):
        return ""
    text = text.strip()
    if role == "user":
        # The legacy rollout includes context and injected tasks as user-role
        # messages. The paginated store can also contain XML control envelopes.
        if re.match(r"role\s*=\s*worker\b", text, re.I):
            text = text.partition("\n\n")[2]
        while prefix := _PREFIX.match(text):
            text = text[prefix.end() :]
        text = _REPLY.sub(_reply, text).strip()
        if re.match(
            r"#\s*AGENTS\.md instructions\b|<[/!]?(?:environment_context|instructions|"
            r"permissions|system|developer|subagent_notification|turn_aborted|heartbeat|"
            r"task_notification|user_instructions|collaboration_mode|image|image_input|"
            r"local_image|send_user_message_question_reply)\b",
            text,
            re.I,
        ):
            return ""
        if re.fullmatch(r"<([a-zA-Z]\w*_\w+)(?:\s+[^>]*)?>.*</\1>", text, re.S):
            return ""
    else:
        text = re.sub(
            r"<oai-mem-citation>.*?(?:</oai-mem-citation>|\Z)", "", text, flags=re.S
        )
    text = re.sub(r"data:[^,\s]*;base64,[\w+/=-]+", "", text, flags=re.I | re.ASCII)
    return text.strip()


def _blocks(role, content):
    if not isinstance(content, list):
        return ""
    expected = "input_text" if role == "user" else "output_text"
    texts = (
        _clean(role, part.get("text"))
        for part in content
        if isinstance(part, dict)
        and part.get("type") in ("text", expected)
        and _visible(part)
    )
    return "\n".join(filter(None, texts))


def _paginated(db, native):
    fields = {r[1] for r in db.execute("PRAGMA table_info(thread_items)")}
    if not fields:
        return None
    sql = "SELECT item_json FROM thread_items WHERE thread_id=?"
    if "item_type" in fields:
        sql += " AND item_type IN ('userMessage','agentMessage','')"
    sql += " ORDER BY rollout_ordinal"
    messages = []
    found = False
    for (raw,) in db.execute(sql, (native,)):
        item = json.loads(raw)
        if not isinstance(item, dict) or item.get("type") not in (
            "userMessage",
            "agentMessage",
        ):
            continue
        found = True
        if not _visible(item):
            continue
        if item["type"] == "userMessage":
            role = "user"
            text = _blocks(role, item.get("content"))
        else:
            role = "assistant"
            text = _clean(role, item.get("text"))
        if text:
            messages.append({"role": role, "text": text})
    return messages if found else None


def _rollout(root, native):
    db = _database(root, "state")
    if db is not None:
        with closing(db):
            fields = {r[1] for r in db.execute("PRAGMA table_info(threads)")}
            if "rollout_path" in fields:
                match = db.execute(
                    "SELECT rollout_path FROM threads WHERE id=?", (native,)
                ).fetchone()
                if match and match[0]:
                    return root / match[0]
    # Pre-index installations have a date hierarchy. Inspect filenames only,
    # without following links or opening any other thread's rollout.
    sessions = root / "sessions"
    if not sessions.is_symlink():
        for folder, dirs, files in os.walk(sessions):
            depth = len(Path(folder).relative_to(sessions).parts)
            dirs[:] = [name for name in dirs if depth < 3 and name.isdigit()]
            for filename in files:
                if filename.endswith(native + ".jsonl"):
                    return Path(folder) / filename
    return None


def _legacy(root, path, native):
    messages = []
    previous = None
    # Pin every directory during the open. A replaced directory or final
    # symlink must not redirect a legacy lookup outside this Codex home.
    with ExitStack() as stack:
        flags = os.O_RDONLY | os.O_NOFOLLOW
        directory = os.open(root, flags | os.O_DIRECTORY)
        stack.callback(os.close, directory)
        try:
            for part in path.relative_to(root).parts[:-1]:
                directory = os.open(part, flags | os.O_DIRECTORY, dir_fd=directory)
                stack.callback(os.close, directory)
            file = os.open(path.name, flags | os.O_NONBLOCK, dir_fd=directory)
        except OSError as exc:
            if exc.errno in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR):
                return []
            raise
        stack.callback(os.close, file)
        if not stat.S_ISREG(os.fstat(file).st_mode):
            return []
        stream = stack.enter_context(os.fdopen(file, "rb", closefd=False))
        for line in stream:
            try:
                row = json.loads(line)
            except (ValueError, RecursionError):
                # A concurrently appended final JSONL frame can be incomplete.
                continue
            if not isinstance(row, dict) or not isinstance(row.get("payload"), dict):
                continue
            kind, item = row.get("type"), row["payload"]
            if kind == "session_meta" and item.get("id", native) != native:
                return []
            if not _visible(item):
                continue
            if kind == "response_item" and item.get("type") == "message":
                role = item.get("role")
                if role not in ("user", "assistant"):
                    continue
                text = _blocks(role, item.get("content"))
            elif kind == "event_msg" and item.get("type") in (
                "user_message",
                "agent_message",
            ):
                role = "user" if item["type"] == "user_message" else "assistant"
                text = _clean(role, item.get("message"))
            else:
                continue
            if not text:
                continue
            # Some releases emit each message in both formats. Keep intentional
            # repeats from the same stream, even for identical short replies.
            if (
                previous
                and previous != kind
                and messages[-1] == {"role": role, "text": text}
            ):
                previous = None
                continue
            messages.append({"role": role, "text": text})
            previous = kind
    return messages


def read(root: Path, native: str) -> list[dict]:
    if not isinstance(native, str) or str(UUID(native)) != native.lower():
        raise ValueError("Codex 会话编号格式不正确。")
    native = native.lower()
    root = root.resolve()
    db = _database(root, "thread_history")
    if db is not None:
        with closing(db):
            messages = _paginated(db, native)
            if messages is not None:
                return messages

    path = _rollout(root, native)
    if path is None or not (
        path.name == native + ".jsonl" or path.name.endswith("-" + native + ".jsonl")
    ):
        return []
    if not path.is_relative_to(root / "sessions") or ".." in path.parts:
        return []
    return _legacy(root, path, native)
