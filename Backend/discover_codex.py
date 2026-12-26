"""Read Codex desktop and CLI index metadata without opening any rollout."""

import math
import os
import re
import sqlite3
import unicodedata
from contextlib import closing
from pathlib import Path
from uuid import UUID


def _rows(db, table, columns):
    # The table and column lists are private constants. Earlier state schemas
    # lack name, thread_source, millisecond timestamps and the projects tables.
    available = {row[1] for row in db.execute(f"PRAGMA table_info({table})")}
    fields = []
    for key in columns.split():
        if key in available:
            if key in ("name", "title"):
                fields.append(f"substr({key}, 1, 121) AS {key}")
            else:
                fields.append(key)
    if fields:
        order = " ORDER BY position" if "position" in fields else ""
        for row in db.execute(f"SELECT {','.join(fields)} FROM {table}{order}"):
            yield dict(row)


def _label(value):
    if not isinstance(value, str) or not value.strip():
        return ""
    line = " ".join(value.strip().splitlines()[0].split())
    if re.match(
        r"<|#*\s*AGENTS\.md\b|role\s*=\s*worker\b|You are (?:an? |Codex\b)|"
        r"(?:system|developer)\s*[:：]",
        line,
        re.I,
    ):
        return ""
    return line if len(line) <= 120 else line[:119] + "…"


def _updated(row):
    for field in ("updated_at_ms", "updated_at", "created_at_ms", "created_at"):
        value = row.get(field)
        if isinstance(value, (float, int)) and math.isfinite(value) and value > 0:
            return value / 1000 if field.endswith("_ms") else value
    return 0


def _path(value):
    if isinstance(value, str) and "\0" not in value and os.path.isabs(value):
        return os.path.normpath(value)
    return ""


def _key(path):
    # HFS/APFS paths may use a different Unicode normalization from the CLI.
    return unicodedata.normalize("NFC", path)


def _read(db):
    projects = {}
    by_path = {}
    for row in _rows(db, "projects", "id name position updated_at_ms updated_at"):
        if pid := row.get("id"):
            projects[pid] = dict(
                native="",
                title=_label(row.get("name")),
                paths=[],
                updated=_updated(row),
                origin="桌面",
            )
    for row in _rows(db, "project_roots", "project_id position path"):
        project = projects.get(row.get("project_id"))
        path = _path(row.get("path"))
        if project and path and path not in project["paths"]:
            project["paths"].append(path)
            by_path[_key(path)] = project
    for project in projects.values():
        if not project["title"]:
            paths = project["paths"]
            project["title"] = (
                _label(Path(paths[0]).name) if paths else ""
            ) or "Codex 项目"
        project["projectName"] = project["title"]
        yield project

    children = {
        row["child_thread_id"]
        for row in _rows(db, "thread_spawn_edges", "child_thread_id")
    }
    for row in _rows(
        db,
        "threads",
        "id name title updated_at_ms updated_at created_at_ms created_at cwd project_id "
        "archived archived_at source thread_source agent_role agent_path agent_nickname "
        "attached_thread_parent_id",
    ):
        # exec includes Liny's own jobs and test runs. has_user_event is not
        # reliable after migration, and some subagents have no agent_role.
        source = row.get("source")
        if (
            source not in (None, "cli", "vscode", "desktop")
            or row.get("thread_source") not in (None, "", "user")
            or row.get("id") in children
            or any(
                row.get(k)
                for k in (
                    "archived",
                    "archived_at",
                    "agent_role",
                    "agent_path",
                    "agent_nickname",
                    "attached_thread_parent_id",
                )
            )
        ):
            continue
        try:
            native = str(UUID(str(row.get("id"))))
        except ValueError:
            continue
        cwd = _path(row.get("cwd"))
        if re.search(
            r"/(?:tmp|T)/(?:Liny-(?:team|routine|edits|tests)|minicode-accept)-[^/]+(?:/|$)",
            cwd,
            re.I,
        ):
            continue
        # Never infer by prefix. A saved home folder would absorb every chat.
        project = projects.get(row.get("project_id")) or by_path.get(_key(cwd))
        item = dict(
            native=native,
            title=_label(row.get("name")) or _label(row.get("title")) or "Codex 对话",
            paths=[cwd] if cwd else list(project["paths"]) if project else [],
            updated=_updated(row),
            origin="CLI" if source == "cli" else "桌面",
        )
        if project:
            item["projectName"] = project["title"]
        yield item


def discover(root: Path) -> list[dict]:
    """Read the newest numbered state index, including committed WAL changes."""
    candidates = []
    for path in root.glob("state_*.sqlite"):
        match = re.fullmatch(r"state_(\d+)\.sqlite", path.name)
        if match and path.is_file():
            candidates.append((int(match[1]), path))
    if not candidates:
        return []
    path = max(candidates)[1]
    uri = path.absolute().as_uri() + "?mode=ro"
    # Do not create WAL or shared memory files for a closed Codex database.
    if not path.with_suffix(".sqlite-wal").exists():
        uri += "&immutable=1"
    with closing(sqlite3.connect(uri, uri=True, timeout=1)) as db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA query_only=ON")
        db.execute("BEGIN")
        return list(_read(db))
