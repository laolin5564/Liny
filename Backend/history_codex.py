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
    # On Python 3.14 Path.as_uri() also loads the HTTP and TLS clients.
    if os.name == "posix" and path.is_absolute():
        from urllib.parse import quote_from_bytes

        uri = "file://" + quote_from_bytes(os.fsencode(path))
    else:
        uri = path.as_uri()
    uri += "?mode=ro"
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
                "is_synthetic",
                "isSidechain",
                "is_sidechain",
                "isInternal",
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
    # After stripping, user envelopes need "<", "#" or a leading "role".
    if role == "user" and ("<" in text or text.startswith(("#", "r", "R"))):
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
    elif "<oai-mem-citation>" in text:
        text = re.sub(
            r"<oai-mem-citation>.*?(?:</oai-mem-citation>|\Z)", "", text, flags=re.S
        )
    if ":" in text:
        text = re.sub(r"data:[^,\s]*;base64,[\w+/=-]+", "", text, flags=re.I | re.ASCII)
    # Python's JSON decoder accepts isolated surrogate escapes. One broken
    # character must not prevent saving all the other turns as UTF-8.
    if not text.isascii():
        text = re.sub(r"[\ud800-\udfff]", "\ufffd", text)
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


def _message_id(item):
    value = item.get("id") or item.get("item_id") or item.get("itemId")
    return value if isinstance(value, str) and value else None


def _append(messages, role, text, gap):
    if gap and messages and role == "assistant":
        messages.append(
            {"role": "user", "text": "〔原记录损坏，无法确认后续回复对应的问题〕"}
        )
    messages.append({"role": role, "text": text})


def _paginated(db, native):
    fields = {r[1] for r in db.execute("PRAGMA table_info(thread_items)")}
    if not fields:
        return None
    # Decode each row ourselves. A truncated UTF-8 sequence in a TEXT column
    # would otherwise abort SQLite's iterator before we can skip that row.
    kind = "item_type" if "item_type" in fields else "NULL"
    turn = "CAST(turn_id AS BLOB)" if "turn_id" in fields else "NULL"
    sql = (
        f"SELECT {kind}, {turn}, CAST(item_json AS BLOB) "
        "FROM thread_items WHERE thread_id=?"
    )
    if "item_type" in fields:
        sql += (
            " AND (item_type IS NULL OR item_type IN ('userMessage','agentMessage',''))"
        )
    sql += " ORDER BY rollout_ordinal"
    messages = []
    found = False
    gap = False
    last_turn = None
    seen = set()
    for indexed_type, indexed_turn, raw in db.execute(sql, (native,)):
        # A typed chat row already establishes this source's precedence.
        # A damaged page must not revive an older JSONL branch.
        if indexed_type in ("userMessage", "agentMessage"):
            found = True
        try:
            item = json.loads(raw)
        except (TypeError, ValueError, RecursionError):
            # A missing prompt must not attach its replies to the last turn.
            if indexed_type != "agentMessage":
                gap = True
            continue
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
        if not text:
            continue
        # Item ids may restart in a new turn. Without a turn id, only
        # consecutive identical records are evidence for a replay.
        turn_id = indexed_turn or item.get("turnId") or item.get("turn_id")
        if turn_id != last_turn or gap:
            seen.clear()
            last_turn = turn_id
        mid = _message_id(item)
        identity = (mid, role, text)
        if mid and identity in seen:
            continue
        if not turn_id:
            seen.clear()
        if mid:
            seen.add(identity)
        _append(messages, role, text, gap)
        gap = False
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
    return _find_rollout(root, native)


def _rollout_name(name, native):
    return name == native + ".jsonl" or name.endswith("-" + native + ".jsonl")


def _find_rollout(root, native, *, replacing=None):
    # Pre-index installations have a date hierarchy. Inspect filenames only,
    # without following links or opening any other thread's rollout.
    sessions = root / "sessions"
    candidate = identity = None
    if not sessions.is_symlink():
        for folder, dirs, files in os.walk(sessions):
            depth = len(Path(folder).relative_to(sessions).parts)
            dirs[:] = [name for name in dirs if depth < 3 and name.isdigit()]
            for filename in files:
                if not _rollout_name(filename, native):
                    continue
                found = Path(folder) / filename
                if found == replacing:
                    continue
                try:
                    info = found.lstat()
                except FileNotFoundError:
                    continue  # The directory changed during the scan.
                if not stat.S_ISREG(info.st_mode):
                    continue
                # A missing path and a legacy index without a path both
                # require one identifiable file. Two names can be hard links.
                key = (info.st_dev, info.st_ino)
                if identity is None:
                    candidate, identity = found, key
                elif key != identity:
                    return None
    return candidate


def _legacy(root, path, native):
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
            if exc.errno == errno.ENOENT:
                return None
            if exc.errno in (errno.ELOOP, errno.ENOTDIR):
                return []
            raise
        stack.callback(os.close, file)
        if not stat.S_ISREG(os.fstat(file).st_mode):
            return []
        stream = stack.enter_context(os.fdopen(file, "rb", closefd=False))
        return _rollout_messages(stream, native)


def _rollout_messages(stream, native):
    messages = []
    starts = []
    explicit_turn = False
    turn_id = None
    gap = False
    seen = set()
    pending = {}
    for line in stream:
        try:
            row = json.loads(line)
        except (ValueError, RecursionError):
            # A partial final frame adds nothing. Only a later reply can
            # expose a missing prompt in the middle of the file.
            if line.strip():
                gap = True
                seen.clear()
                pending.clear()
            continue
        if not isinstance(row, dict) or not isinstance(row.get("payload"), dict):
            continue
        kind, item = row.get("type"), row["payload"]
        if kind == "session_meta" and item.get("id", native) != native:
            return []
        typ = item.get("type")
        if kind == "response_item" and typ == "message":
            role = item.get("role")
            if role not in ("user", "assistant"):
                continue
        elif kind == "event_msg" and typ in ("user_message", "agent_message"):
            role = "user" if typ == "user_message" else "assistant"
        elif kind == "event_msg" and typ in (
            "task_started",
            "turn_started",
            "task_complete",
            "turn_complete",
            "turn_aborted",
            "thread_rolled_back",
        ):
            if not _visible(item) or not _visible(row):
                continue
            if typ == "thread_rolled_back":
                count = item.get("num_turns")
                if type(count) is not int or count <= 0 or not starts:
                    continue
                keep = max(0, len(starts) - count)
                del messages[starts[keep] :]
                del starts[keep:]
            explicit_turn = typ in ("task_started", "turn_started")
            if explicit_turn:
                # One task can contain several user messages from steering.
                if turn_id and turn_id == item.get("turn_id"):
                    continue
                starts.append(len(messages))
            turn_id = item.get("turn_id") if explicit_turn else None
            seen.clear()
            pending.clear()
            gap = False
            continue
        else:
            continue
        if not _visible(item) or not _visible(row):
            continue
        text = (
            _blocks(role, item.get("content"))
            if kind == "response_item"
            else _clean(role, item.get("message"))
        )
        if not text:
            continue

        # In old files without task markers a new question after an answer
        # must not disappear just because the writer changed event formats.
        if (
            not explicit_turn
            and role == "user"
            and messages
            and messages[-1]["role"] == "assistant"
        ):
            seen.clear()
            pending.clear()
        if mid := _message_id(item):
            identity = (kind, mid, role, text)
            if identity in seen:
                continue
            seen.add(identity)
        # Pair mirrors one-for-one. Distinct item IDs prove two occurrences
        # even when the user repeats the same steering message within a task.
        side = kind == "event_msg"
        mirror = (role, text, not side)
        copies = pending.get(mirror)
        if copies and (mid is None or mid in copies or None in copies):
            if mid is None and None not in copies:
                # Each known ID occurs only once on this side (seen above).
                copies.popitem()
            else:
                match = mid if mid in copies else None
                copies[match] -= 1
                if not copies[match]:
                    del copies[match]
            if not copies:
                del pending[mirror]
            continue
        copies = pending.setdefault((role, text, side), {})
        copies[mid] = copies.get(mid, 0) + 1
        if not explicit_turn and (role == "user" or gap):
            starts.append(len(messages))
        _append(messages, role, text, gap)
        gap = False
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
    if path is None or not _rollout_name(path.name, native):
        return []
    if not path.is_relative_to(root / "sessions") or ".." in path.parts:
        return []
    rows = _legacy(root, path, native)
    if rows is not None:
        return rows
    # A genuinely missing file may have moved to another date directory.
    # Empty, hidden, unreadable and invalid sources never select another branch.
    moved = _find_rollout(root, native, replacing=path)
    return (_legacy(root, moved, native) or []) if moved else []
