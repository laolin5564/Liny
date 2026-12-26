"""Read-only, per-source catalog. No external record is a job or a submission."""

import math
import os
import re
import unicodedata
from functools import lru_cache
from pathlib import Path
from uuid import UUID

import discover_agy
import discover_codex

SOURCES = ("codex", "agy", "claude")
ERRORS = {
    "codex": "读取 Codex 索引失败，请稍后刷新。",
    "agy": "读取 Antigravity 索引失败，请稍后刷新。",
    "claude": "暂时无法读取 Claude Code 会话，请检查连接后刷新。",
}


def _text(value):
    if not isinstance(value, str):
        return ""
    return " ".join(value.split())[:120]


def _paths(values):
    if not isinstance(values, list):
        return []
    return list(
        dict.fromkeys(
            os.path.normpath(path)
            for path in values
            if isinstance(path, str) and path.startswith("/") and "\0" not in path
        )
    )


def _native(value):
    try:
        return str(UUID(str(value)))
    except ValueError:
        return ""


def _links(source, turns):
    """Only an initialized turn can link to an existing Liny conversation."""
    links = {}
    for t in turns:
        if (t.get("provider") or "claude") != source or not t.get("_initialized"):
            continue
        sid = t.get("sid", "")
        native = _native(t.get("native"))
        if not native or not re.fullmatch("[a-f0-9]{32}", sid):
            continue
        key = (sid, t["project"])
        if links.setdefault(native, key) != key:
            links[native] = None
    return links


def catalog(source, records, store, turns, *, local_claude=False):
    links = _links(source, turns)
    rows = []
    seen = set()

    @lru_cache(maxsize=None)
    def local_folder(raw):
        path = Path(raw)
        try:
            path = path.resolve()
            inside = path == store or store in path.parents
            if inside:
                return None
            available = path not in store.parents and path.is_dir()
            return unicodedata.normalize("NFC", str(path)), available
        except (OSError, RuntimeError):
            return raw, False

    for rec in records:
        if not isinstance(rec, dict):
            continue
        native = _native(rec.get("native"))
        if not native and (rec.get("native") != "" or source == "claude"):
            continue
        if native:
            if native in seen:
                continue
            seen.add(native)
        origin = _text(rec.get("origin"))
        title = _text(rec.get("title"))
        name = _text(rec.get("projectName"))
        paths = _paths(rec.get("paths"))
        link = links.get(native)
        if source == "claude" and link:
            sid = link[0]
            if (
                origin != "Liny 副本"
                or UUID(native).hex != sid
                or not any(
                    p.endswith(f"/.local/share/minicode/v1/sessions/{sid}/workspace")
                    for p in paths
                )
            ):
                link = None
        remote = source == "claude" and not local_claude and not link
        folders = []
        for raw in [link[1]] if link else paths:
            if source == "claude" and not link:
                # Equal paths on the two Macs need not refer to the same files.
                if (
                    origin not in ("CLI", "Mac mini")
                    or "/.local/share/minicode/" in raw
                    or "/.local/share/ccmini/" in raw
                ):
                    continue
            if remote:
                path, available = raw, False
            else:
                info = local_folder(raw)
                if not info:
                    continue
                path, available = info
                if native and not link:
                    # A Codex chat with an automatically generated working
                    # directory is still searchable, but is not a saved project.
                    if (
                        source == "codex"
                        and not name
                        and not (origin == "CLI" and available)
                        and not (Path(path) / ".git").exists()
                    ):
                        continue
                    if source == "agy" and (not available or "/LocalSessions/" in raw):
                        continue
            if any(f["path"] == path for f in folders):
                continue
            folders.append(
                {
                    "path": path,
                    "name": name
                    or (title if not native else "")
                    or Path(path).name
                    or path,
                    "remote": remote,
                    "available": available,
                }
            )
        if not native and not folders:
            continue
        stamp = rec.get("updated")
        if (
            not isinstance(stamp, (float, int))
            or not math.isfinite(stamp)
            or not 0 < stamp < 253402300800
        ):
            stamp = 0
        rows.append(
            {
                "source": source,
                "origin": ("本机" if local_claude else "远程 Mac") if source == "claude" and origin in ("CLI", "Mac mini") else origin,
                "native": native,
                "title": title or "未命名会话",
                "paths": paths,
                "folders": folders,
                "updated": stamp,
                "linked": link[0] if link else None,
            }
        )
    return rows


def scan(source, transport, store, turns):
    event = {"kind": "discovery", "source": source}
    try:
        if source == "codex":
            rows = discover_codex.discover(
                Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
            )
        elif source == "agy":
            rows = discover_agy.discover(Path.home())
        else:
            rows = transport.discover_sessions()
        event["records"] = catalog(source, rows, store, turns, local_claude=getattr(transport, "local", False) is True)
    except Exception:  # noqa: BLE001 - external indexes and remote diagnostics stay private
        event["message"] = ERRORS[source]
    return event
