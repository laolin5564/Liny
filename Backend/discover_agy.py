"""Read local Antigravity conversation headers and IDE folder references."""

from __future__ import annotations

import json
import math
import sqlite3
import uuid
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import unquote, urlsplit

_SOURCES = {"antigravity-cli": "CLI", "antigravity": "桌面", "antigravity-ide": "IDE"}
_COLUMNS = (
    "conversation_id",
    "title",
    "last_modified_time",
    "workspace_uris",
    "app_data_dir",
    "step_count",
    "archived",
    "non_top_level",
    "nesting_depth",
    "parent_conversation_id",
    "spawner_conversation_id",
)


def _label(value):
    if not isinstance(value, str):
        return ""
    label = " ".join(value.split())
    return label if len(label) <= 120 else label[:119] + "…"


def _flag(value):
    return value not in (None, "", 0, "0", "false", "False")


def _timestamp(value):
    try:
        number = float(value)
        return number if math.isfinite(number) else 0
    except (TypeError, ValueError):
        try:
            stamp = datetime.fromisoformat(value)
            if stamp.tzinfo is None:
                stamp = stamp.replace(tzinfo=timezone.utc)
            return stamp.timestamp()
        except (TypeError, ValueError, OverflowError, OSError):
            return 0


def _paths(value):
    if not isinstance(value, str):
        return []
    try:
        items = json.loads(value)
    except ValueError:
        items = value
    paths = []
    for item in items if isinstance(items, list) else [items]:
        if not isinstance(item, str):
            continue
        try:
            url = urlsplit(item)
            if url.scheme == "file" and url.netloc.lower() in ("", "localhost"):
                item = unquote(url.path, errors="strict")
        except ValueError:
            continue
        if item.startswith("/") and "\0" not in item and item not in paths:
            paths.append(item)
    return paths


def _headers(db):
    # FTS stores names in a header row, separate from all message chunks.
    try:
        fields = {row[1] for row in db.execute("PRAGMA table_info(conversations_fts)")}
        if "conversation_id" not in fields:
            return {}
        title = "title" if "title" in fields else "NULL"
        project = "project" if "project" in fields else "NULL"
        archived = "archived" if "archived" in fields else "NULL"
        where = " WHERE chunk_index=-1" if "chunk_index" in fields else ""
        sql = f"SELECT conversation_id,{title},{project},{archived} FROM conversations_fts{where}"
        return {
            cid: (_label(t), _label(p), _flag(a)) for cid, t, p, a in db.execute(sql)
        }
    except sqlite3.Error:
        # Some SQLite builds cannot open this optional virtual table.
        return {}


def _index(root):
    file = root / "conversation_summaries.db"
    if not file.is_file():
        return None
    # Use the live WAL when present. Avoid creating sidecars for inactive stores.
    uri = file.absolute().as_uri() + "?mode=ro"
    if not file.with_suffix(".db-wal").exists():
        uri += "&immutable=1"
    with closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as db:
        db.execute("PRAGMA query_only=ON")
        fields = {
            row[1] for row in db.execute("PRAGMA table_info(conversation_summaries)")
        }
        if not fields:  # The IDE can leave a completely uninitialized SQLite file.
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table'").fetchone():
                raise sqlite3.DatabaseError("缺少会话索引表")
            return None
        if "conversation_id" not in fields:
            raise sqlite3.DatabaseError("缺少会话编号")
        columns = [name for name in _COLUMNS if name in fields]
        query = "SELECT " + ",".join(columns) + " FROM conversation_summaries"
        headers = _headers(db)
        rows = [dict(zip(columns, row)) for row in db.execute(query)]

    folder = root / "conversations"
    owned = {p.stem for p in folder.glob("*") if p.suffix in (".db", ".pb")}
    results = []
    for row in rows:
        try:
            cid = str(uuid.UUID(str(row["conversation_id"])))
        except ValueError:
            continue
        store = Path(str(row.get("app_data_dir") or "")).name
        updated = _timestamp(row.get("last_modified_time"))
        title, project, archived = headers.get(cid, ("", "", False))
        record = dict(
            native=cid,
            title=_label(row.get("title")) or title or "未命名会话",
            paths=_paths(row.get("workspace_uris")),
            updated=updated,
            origin=_SOURCES.get(store, _SOURCES[root.name]),
        )
        if project and project != "CLI Project":
            record["projectName"] = project
        # The desktop and CLI mirror one another, sometimes with stale or
        # incomplete flags. Keep even excluded headers until after deduplication.
        rank = (cid in owned, store == root.name, updated, bool(title))
        hidden = any(
            _flag(row.get(key))
            for key in (
                "archived",
                "parent_conversation_id",
                "spawner_conversation_id",
                "non_top_level",
                "nesting_depth",
            )
        )
        empty = row.get("step_count") in (0, "0")
        results.append((rank, record, hidden or empty or archived))
    return results


def _ide_folders(home, known):
    support = home / "Library/Application Support"
    for name in ("Antigravity", "Antigravity IDE"):
        storage = support / name / "User/workspaceStorage"
        for file in storage.glob("*/workspace.json"):
            try:
                metadata = json.loads(file.read_text(encoding="utf-8"))
                updated = file.stat().st_mtime
            except (OSError, ValueError):
                continue
            if not isinstance(metadata, dict):
                continue
            for path in _paths(metadata.get("folder")):
                if path not in known:
                    known.add(path)
                    yield dict(
                        native="",
                        title=_label(Path(path).name) or _label(path) or "IDE 项目",
                        paths=[path],
                        updated=updated,
                        origin="IDE",
                    )


def discover(home: Path) -> list[dict]:
    """Return primary conversations and any additional IDE folders."""
    best = {}
    failures = []
    read_index = False
    for name in _SOURCES:
        try:
            rows = _index(home / ".gemini" / name)
        except (sqlite3.Error, OSError) as exc:
            failures.append(exc)
            continue
        if rows is None:
            continue
        read_index = True
        for rank, record, hidden in rows:
            cid = record["native"]
            if cid not in best or best[cid][0] < rank:
                best[cid] = (rank, record, hidden)
    records = [record for _, record, hidden in best.values() if not hidden]
    paths = {path for record in records for path in record["paths"]}
    records.extend(_ide_folders(home, paths))
    if failures and not read_index and not records:
        raise RuntimeError("无法读取 Antigravity 会话索引") from failures[0]
    return sorted(records, key=lambda record: record["updated"], reverse=True)
