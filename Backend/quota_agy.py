"""Read shared Antigravity quota windows through the signed-in official CLI."""

from __future__ import annotations

import json
import re
from datetime import datetime
from pathlib import Path

import provider_cli as cli
from provider_stream import PublicError

# Only these public bucket identifiers are displayed. Free-form command output
# can contain account details and must not be passed to the UI.
_GROUPS = (
    ("gemini", "Gemini", "Antigravity 的 Gemini 模型共享此额度。"),
    ("3p", "Claude / GPT", "Antigravity 账户内 Claude 和 GPT 共享此额度。"),
)
_WINDOWS = (("5h", "5 小时"), ("weekly", "每周"))
_LOGIN = re.compile(
    r"\bagy login\b|\b(?:login|sign[ -]?in) required\b|\bsigned out\b|"
    r"\b(?:session|credentials?|oauth token) (?:has |have )?expired\b",
    re.I,
)


def _error(status: str, message: str) -> dict:
    return {"status": status, "message": message, "windows": []}


def _reset(value):
    if not isinstance(value, str):
        return None
    try:
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if stamp.tzinfo is not None:
            return int(stamp.timestamp())
    except (ValueError, OverflowError, OSError):
        pass
    return None


def _windows(raw: str) -> list[dict]:
    # agy can print a startup warning on stderr before the JSON envelope.
    start = re.search(r"(?m)^\s*\{", raw)
    if not start:
        return []
    payload, _ = json.JSONDecoder().raw_decode(raw, start.end() - 1)
    if not isinstance(payload, dict) or payload.get("status") != "SUCCESS":
        return []
    command = payload.get("command")
    if not isinstance(command, dict) or command.get("name") != "usage":
        return []
    data = command.get("data")
    if not isinstance(data, dict) or not isinstance(data.get("groups"), list):
        return []
    found = {}
    for group in data["groups"]:
        if not isinstance(group, dict) or not isinstance(group.get("buckets"), list):
            continue
        for bucket in group["buckets"]:
            if isinstance(bucket, dict) and isinstance(bucket.get("id"), str):
                found[bucket["id"]] = bucket

    result = []
    for prefix, name, detail in _GROUPS:
        for window, duration in _WINDOWS:
            bucket = found.get(f"{prefix}-{window}")
            if not bucket:
                continue
            row = {"label": f"{name} · {duration}", "detail": detail}
            value = bucket.get("remaining_fraction")
            if type(value) in (int, float) and 0 <= value <= 1:
                row["remaining"] = round(value * 100, 2)
            reset = _reset(bucket.get("reset_time"))
            if reset is not None:
                row["resetsAt"] = reset
            if "remaining" in row or "resetsAt" in row:
                result.append(row)
    return result


def read() -> dict:
    """Return only quota data. Never fall back to a model prompt or a login."""
    missing = _error("missing", "未找到 Antigravity CLI（agy）。")
    try:
        exe = cli._binary("agy")
    except (OSError, PublicError):
        return missing
    try:
        code, output = cli._execute(
            [exe, "usage", "--json"],
            Path.home(),
            lambda: False,
            timeout=15,
            include_stderr=True,
        )
        raw = cli.ANSI.sub("", output.decode("utf-8", "replace"))
        if code == 0:
            windows = _windows(raw)
            if windows:
                return {"status": "ok", "windows": windows}
        if cli.AUTH_FAILURE.search(raw) or _LOGIN.search(raw):
            return _error("login", cli.LOGIN["agy"])
    except FileNotFoundError:
        return missing
    except PublicError:
        return _error("unavailable", "读取 Antigravity 额度超时，请稍后重试。")
    except (OSError, ValueError, RecursionError):
        pass
    return _error(
        "unavailable", "暂时无法读取 Antigravity 额度，请检查网络和 CLI 版本。"
    )
