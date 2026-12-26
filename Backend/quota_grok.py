"""Grok Build subscription quota, using only advertised, non-chat CLI commands."""

from __future__ import annotations

import json
import re
from datetime import datetime

import provider_cli as cli


_UNSUPPORTED = "当前 Grok Build CLI 不支持订阅额度查询，可在 Grok 的用量页查看。"
_UNAVAILABLE = "暂时无法读取 Grok Build 订阅额度。"
_AUTH = re.compile(
    r"invalid_grant|unauthorized|(?:session|sign-in|login|token) (?:has )?expired|"
    r"not[_ -]authenticated|login[_ -]required|signed[_ -]out|登录已失效",
    re.I,
)
_NO_USAGE = re.compile(
    r"unknown (?:command|subcommand|flag)|unrecognized (?:command|subcommand|option|flag|argument)|"
    r"can['’]t show your plan|run /usage inside|unsupported|not supported",
    re.I,
)
_LABELS = {"weekly": "每周", "monthly": "每月", "daily": "每日"}


def _problem(status: str, message: str) -> dict:
    return {"status": status, "message": message, "windows": []}


def _commands(help_text: str) -> set[str]:
    # Older Grok treats bare positional arguments as prompts. Only trust complete
    # top-level command names under Commands, never a usage banner or examples.
    section = False
    indent = None
    commands = set()
    for line in help_text.expandtabs().splitlines():
        if not section:
            section = line.strip().lower() in {"commands:", "available commands:"}
            continue
        if not line.strip():
            continue
        if not line.startswith(" "):
            break
        width = len(line) - len(line.lstrip())
        if indent is None:
            indent = width
        if width == indent:
            commands.add(line.split()[0])
    return commands


def _reset(value):
    if isinstance(value, str):
        try:
            stamp = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
            if stamp.tzinfo is not None:
                return int(stamp.timestamp())
        except (ValueError, OverflowError, OSError):
            pass
    if type(value) in (int, float) and 0 < value < 100_000_000_000:
        return int(value)
    return None


def _parse(text: str) -> dict:
    # The official command may print a diagnostic before its JSON. Do not expose
    # arbitrary CLI output, account identifiers, or unrelated session token totals.
    start, end = text.find("{"), text.rfind("}")
    if start == -1 or end < start:
        return _problem("unavailable", _UNAVAILABLE)
    data = json.loads(text[start : end + 1])
    if not isinstance(data, dict) or data.get("status") != "ok":
        return _problem("unavailable", _UNAVAILABLE)
    period = str(data.get("period", "")).strip().lower()
    window = {"label": _LABELS.get(period, "订阅额度")}
    used = data.get("usedPercent")
    count = data.get("remainingRequests")
    if type(used) in (int, float) and 0 <= used <= 100:
        window["remaining"] = round(100.0 - used, 2)
    elif isinstance(count, int) and not isinstance(count, bool) and count >= 0:
        window["detail"] = f"剩余 {count} 次"
    else:
        return _problem("unavailable", "Grok Build 暂未返回可用的订阅额度。")
    reset = _reset(data.get("resetsAt"))
    if reset is not None:
        window["resetsAt"] = reset
    return {"status": "ok", "windows": [window]}


def _needs_login(text):
    return bool(cli.AUTH_FAILURE.search(text) or _AUTH.search(text))


def read() -> dict:
    """Read the CLI's plan window. Never pass /usage as a headless prompt."""
    try:
        exe = cli._binary("grok")
    except (cli.PublicError, OSError):
        return _problem("missing", "未找到 Grok Build CLI。")

    def run(*args):
        return cli._check(exe, list(args), lambda: False, combined=True)

    try:
        code, help_text = run("--help")
        if code:
            return _problem("unavailable", _UNAVAILABLE)
        commands = _commands(help_text)
        if "usage" not in commands:
            # grok 0.2.93 reports "not authenticated" on stdout with exit code 0.
            if "models" in commands:
                _, models = run("models")
                if _needs_login(models):
                    return _problem(
                        "login",
                        "Grok Build 未登录或登录已失效。当前 CLI 也不支持额度查询。",
                    )
            return _problem("unsupported", _UNSUPPORTED)

        code, result = run("usage", "--json")
        if _needs_login(result):
            return _problem("login", cli.LOGIN["grok"])
        if _NO_USAGE.search(result):
            return _problem("unsupported", _UNSUPPORTED)
        if code:
            return _problem("unavailable", _UNAVAILABLE)
        return _parse(result)
    except (cli.PublicError, OSError, ValueError, OverflowError, RecursionError):
        return _problem("unavailable", _UNAVAILABLE)
