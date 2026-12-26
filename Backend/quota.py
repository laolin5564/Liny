"""Read account limits without submitting chat prompts or opening credential files."""

from __future__ import annotations

import contextlib
import json
import math
import os
import re
import selectors
import subprocess
import time
import uuid
from datetime import datetime
from pathlib import Path

import provider_cli as cli
import provider_registry as providers

SOURCES = providers.quota_sources()
_CLAUDE = {
    "five_hour": "5 小时",
    "seven_day": "每周",
    "seven_day_opus": "Opus · 每周",
    "seven_day_sonnet": "Sonnet · 每周",
    "seven_day_oauth_apps": "OAuth 应用 · 每周",
}


def _error(status, message):
    return {"status": status, "message": message, "windows": []}


def _remaining(used):
    if type(used) in (int, float) and 0 <= used <= 100:
        return round(100 - used, 4)
    return None


def _stamp(value):
    if isinstance(value, str):
        try:
            dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
            value = dt.timestamp() if dt.tzinfo else None
        except (ValueError, OSError, OverflowError):
            return None
    if (
        type(value) in (float, int)
        and 0 < value < 100_000_000_000
        and math.isfinite(value)
    ):
        return value
    return None


def _window(label, used, reset):
    window = {"label": label}
    remaining = _remaining(used)
    when = _stamp(reset)
    if remaining is not None:
        window["remaining"] = remaining
    if when is not None:
        window["resetsAt"] = when
    return window if len(window) > 1 else None


def _claude(transport):
    header, _, raw = transport._call("quota", uuid.uuid4().hex).partition(b"\n")
    state = header.strip()
    if state in (b"no_login", b"wrong_auth", b"wrong_provider", b"wrong_plan", b"key_auth"):
        return _error("login", "请在 Claude 主机上检查 Claude 官方订阅登录。")
    if state == b"missing_cli":
        return _error("missing", "Claude 主机上找不到 Claude Code。")
    if state != b"ok":
        return _error("unavailable", "无法读取 Claude 主机的额度，请检查桌面连接。")
    windows = []
    for record in json.loads(raw or b"{}").get("windows") or []:
        if not isinstance(record, dict):
            continue
        key = record.get("window")
        label = _CLAUDE.get(key)
        if (
            not label
            and isinstance(key, str)
            and re.fullmatch(r"model:[a-zA-Z0-9 /_().+-]{1,60}", key)
        ):
            label = key[6:].strip()
        if label and (row := _window(label, record.get("used"), record.get("reset"))):
            windows.append(row)
    if not windows:
        return _error("unavailable", "Claude 未返回订阅额度，请稍后刷新。")
    return {"status": "ok", "windows": windows}


def _rpc_limits(executable):
    return _rpc_account(executable, "account/rateLimits/read")


def _rpc_account(executable, method, *, timeout=18, **params):
    """Read only account metadata or rate limits from the local Codex app-server."""
    if method not in {"account/read", "account/rateLimits/read"}:
        raise ValueError("无效的 Codex 账号查询。")
    home = Path.home()
    proc = subprocess.Popen(
        [executable, "app-server", "--listen", "stdio://"],
        env=cli._environment(home),
        cwd=home,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )

    def send(method, number=None, **params):
        frame = {"method": method, "params": params}
        if number is not None:
            frame["id"] = number
        proc.stdin.write(json.dumps(frame).encode() + b"\n")
        proc.stdin.flush()

    try:
        with selectors.DefaultSelector() as reader:
            reader.register(proc.stdout, selectors.EVENT_READ)
            send(
                "initialize",
                0,
                clientInfo={"name": "liny", "title": "Liny", "version": "2.0.0"},
            )
            deadline = time.monotonic() + timeout
            expected = 0
            buf = bytearray()
            while (timeout := deadline - time.monotonic()) > 0 and reader.select(
                timeout
            ):
                data = os.read(proc.stdout.fileno(), 65536)
                if not data:
                    break
                buf.extend(data)
                while (end := buf.find(b"\n")) >= 0:
                    line = bytes(buf[:end])
                    del buf[: end + 1]
                    try:
                        event = json.loads(line)
                    except ValueError:
                        continue
                    if (
                        not isinstance(event, dict)
                        or event.get("id") != expected
                        or "method" in event
                    ):
                        continue
                    if "error" in event or expected == 1:
                        return event
                    expected = 1
                    send("initialized")
                    send(method, 1, **params)
        raise TimeoutError
    finally:
        with contextlib.suppress(OSError):
            proc.stdin.close()
        proc.stdout.close()
        cli._stop(proc)


def _duration(minutes, default):
    if not isinstance(minutes, int) or isinstance(minutes, bool) or minutes <= 0:
        return default
    if minutes == 10080:
        return "每周"
    if minutes % 1440 == 0:
        return f"{minutes // 1440} 天"
    if minutes % 60 == 0:
        return f"{minutes // 60} 小时"
    return f"{minutes} 分钟"


def _codex_response(reply):
    if "error" in reply:
        err = str(reply.get("error", "")).lower()
        if "429" in err or "too many requests" in err:
            return _error("limited", "Codex 额度查询过于频繁，请稍后再试。")
        if (
            cli.AUTH_FAILURE.search(err)
            or "401" in err
            or "unauthorized" in err
            or "requires chatgpt" in err
        ):
            return _error("login", cli.LOGIN["codex"])
        return _error("unavailable", "Codex 额度查询失败，请稍后重试。")
    result = reply.get("result") or {}
    primary = result.get("rateLimits") or {}
    groups = result.get("rateLimitsByLimitId") or {}
    limits = {}
    if isinstance(primary, dict) and primary:
        limits[primary.get("limitId") or "codex"] = primary
    if isinstance(groups, dict):
        for key, group in groups.items():
            if isinstance(group, dict) and group:
                limits[group.get("limitId") or key] = group
    rows = []
    for key, group in limits.items():
        prefix = ""
        if key != "codex":
            name = group.get("limitName") or key
            if not isinstance(name, str) or not re.fullmatch(r"[\w .:/+-]{1,64}", name):
                name = "其他模型"
            prefix = name + " · "
        for field, default in (("primary", "主额度"), ("secondary", "次额度")):
            value = group.get(field)
            if not isinstance(value, dict):
                continue
            label = prefix + _duration(value.get("windowDurationMins"), default)
            row = _window(label, value.get("usedPercent"), value.get("resetsAt"))
            if row and row not in rows:
                rows.append(row)
    if not rows:
        return _error("unavailable", "Codex 暂未返回可用的 ChatGPT 订阅额度。")
    return {"status": "ok", "windows": rows}


def _codex():
    try:
        executable = cli._binary("codex")
    except cli.PublicError:
        return _error("missing", "找不到 Codex CLI。")
    return _codex_response(_rpc_limits(executable))


def read(provider, transport, key=""):
    adapter = providers.get(provider)
    source = adapter.quota_source or adapter.title
    try:
        result = (
            providers.read_quota(provider, transport=transport, key=key)
            if adapter.quota
            else _error("unavailable", "这个智能体没有可查询的额度。")
        )
    except Exception:  # noqa: BLE001 - don't expose process, account or transport diagnostics
        msg = (
            "连接 Claude 主机失败，请检查网络。"
            if not adapter.local
            else "暂时无法读取额度，请稍后刷新。"
        )
        result = _error("unavailable", msg)
    return {**result, "provider": provider, "checkedAt": time.time(), "source": source}
