"""Local, signed-in command line providers. No SDK, secrets or proxy endpoints."""

from __future__ import annotations

import base64
import json
import os
import re
import selectors
import shutil
import signal
import subprocess
import sys
import time
import uuid
from collections.abc import Callable
from contextlib import ExitStack, suppress, contextmanager
from contextvars import ContextVar
from itertools import count
from pathlib import Path
from tempfile import TemporaryDirectory

import codex_rpc
import mcp_hub
import mcp_inject
import provider_registry as providers
from provider_stream import PublicError, Stream
from steering import Inbox

EFFORTS = providers.EFFORTS
MODEL = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9._+-]*")
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
_AUTH_DENIED = (
    r"not (?:authenticated|signed in|logged in)|authentication required|"
    r"unauthenticated|\b(?:signed|logged) out\b|未登录"
)
_AUTH_RETRY = r"please (?:log ?in|sign ?in)|authentication failed"
AUTH_FAILURE = re.compile(_AUTH_DENIED + "|" + _AUTH_RETRY, re.I)
_AGY_LOGIN = re.compile(
    _AUTH_DENIED + r"|\b(?:login|sign[ -]?in) required\b|"
    r"\b(?:session|credentials?|oauth token) (?:has |have )?expired\b|"
    r"\b(?:unauthorized|invalid_grant)\b|\b(?:http|status(?: code)?)[: =]+401\b",
    re.I,
)
_AGY_RETRY = re.compile(
    _AUTH_RETRY + r"""|\b(?:run|use|try)\s+[`'"]?agy login\b(?!\s+--)"""
    r"|\A\s*agy login[.!]?\s*\Z",
    re.I,
)
_AGY_SIGNED_IN = re.compile(
    r"^[ \t]*(?:[✓✔✅]\s*)?(?:(?:you are|status:)\s+)?"
    r"(?:(?:currently|successfully)\s+)?(?:(?:signed in|logged in|authenticated)"
    r"(?:\s+(?:as|using|with|via|to|successfully)\b|[.!]?\s*$)|已登录)",
    re.I | re.M,
)
_AGY_NETWORK = re.compile(
    r"\b(?:timeout|timed out|deadline exceeded|connection (?:reset|refused|failed|closed)|"
    r"no such host|network(?:error)?|temporary failure in name resolution|"
    r"dns|enotfound|eai_again|econn(?:reset|refused|aborted)|e(?:host|net)unreach|"
    r"etimedout|failed to (?:connect|fetch)|bad gateway|service unavailable)\b|网络错误|网络不可用",
    re.I,
)
CHATGPT = re.compile(r"^\s*logged in (?:using|with|via) chatgpt\b", re.I | re.M)
LOGIN = {
    "codex": "请在这台 Mac 的 Codex CLI 使用 ChatGPT 账号登录。",
    "agy": "请在这台 Mac 的 Antigravity CLI 登录 Google 账号。",
    "grok": "请在这台 Mac 使用 grok login --oauth 登录 Grok Build。",
}
_APPS = {
    "codex": ("ChatGPT", "Codex"),
    "agy": ("Antigravity", "Google Antigravity"),
    "grok": ("Grok", "Grok Build"),
}
_BUNDLED = {
    "codex": (
        "codex-cli/bin/codex",
        "codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "codex",
        "bin/codex",
    ),
    "agy": ("bin/agy", "agy"),
    "grok": ("bin/grok", "grok"),
}
_API_LOGIN = re.compile(
    r"\b(?:logged in (?:using|with|via)|authenticated (?:using|with|via)|"
    r"auth(?:entication)?(?: method| mode)?\s*[:=]|using)\s+(?:an?\s+)?"
    r"(?:[\w.-]+\s+)?api[ _-]?key\b|\bgemini api key\b|"
    r"\b(?:GEMINI|GROK|XAI)_API_KEY\b.*\b(?:set|required|missing)\b",
    re.I,
)


class _LoginProblem(PublicError):
    """A public status and a fixed diagnostic, never the CLI's raw answer."""

    def __init__(self, state, message):
        self.state = state
        super().__init__(message)


def _check_key(provider, raw):
    if _API_LOGIN.search(raw):
        raise _LoginProblem("key", "检测到 API 密钥模式。" + LOGIN[provider])


class _Cancelled(Exception):
    pass


class _TransientCheck(PublicError):
    """Only a status lookup failed. No user message has been sent."""


def _agy_needs_login(raw):
    # A network error may include a generic login suggestion. Explicit denials
    # such as HTTP 401 still win, even if the CLI also reports a timeout.
    if _AGY_LOGIN.search(raw):
        return True
    return bool(_AGY_RETRY.search(raw) and not _AGY_NETWORK.search(raw))


class _StatusTimeout(_TransientCheck):
    def __init__(self, partial):
        super().__init__("读取本机智能体状态超时，请稍后重试。")
        # A CLI can print its login diagnostic before stalling at a prompt.
        text = ANSI.sub("", partial.decode("utf-8", "replace"))
        self.agy_login = _agy_needs_login(text)


def _protocol(provider) -> providers.CLIAdapter:
    try:
        factory = providers.get(provider).cli
    except ValueError:
        factory = None
    if not factory:
        raise PublicError("不支持的本机命令行智能体。")
    return factory()


def _binary(provider):
    _protocol(provider)
    found = shutil.which(provider, path=_path())
    if found:
        return found
    detected = ""
    # The GUI app's executable is not a CLI. Try known command entry points
    # only, without opening the app, its databases or its browser session.
    for folder in (Path.home() / "Applications", Path("/Applications")):
        for name in _APPS.get(provider, ()):
            app = folder / (name + ".app")
            if not app.is_dir():
                continue
            detected = detected or name
            for suffix in _BUNDLED[provider]:
                path = app / "Contents/Resources" / suffix
                if path.is_file() and os.access(path, os.X_OK):
                    return str(path)
    prefix = f"已找到 {detected} 桌面应用，" if detected else ""
    raise _LoginProblem(
        "missing", prefix + f"未找到 {provider} 命令，请安装对应的官方 CLI。"
    )


def _path():
    home = Path.home()
    return os.pathsep.join(
        dict.fromkeys(
            [
                str(home / ".local/bin"),
                str(home / ".grok/bin"),
                str(home / ".codex/packages/standalone/current/bin"),
                "/opt/homebrew/bin",
                "/usr/local/bin",
                str(home / ".npm-global/bin"),
                str(home / ".volta/bin"),
                *(
                    item
                    for item in os.environ.get("PATH", os.defpath).split(os.pathsep)
                    if os.path.isabs(item)
                ),
            ]
        )
    )


# Probes may overlap other probes or turns. Never mutate the engine's os.environ.
_codex_home = ContextVar("codex_home", default=None)


@contextmanager
def codex_profile(root, account):
    if not account or account == "default":
        yield
        return
    if not isinstance(account, str) or not re.fullmatch("[a-f0-9]{32}", account):
        raise PublicError("Codex 账号编号无效。")
    path = root / "CodexAccounts" / account
    if not path.is_dir():
        raise PublicError("找不到指定的 Codex 账号目录，请在账号中心检查登录。")
    token = _codex_home.set(str(path))
    try:
        yield
    finally:
        _codex_home.reset(token)


def _environment(workspace):
    # Keep CLI-owned desktop login and toolchains. Never select API-key mode
    # or redirect requests using the parent process's API configuration.
    excluded = (
        "OPENAI_",
        "AZURE_OPENAI_",
        "OPENROUTER_",
        "ANTHROPIC_",
        "CLAUDE_CODE_",
        "XAI_",
        "X_AI_",
        "GROK_",
        "GEMINI_",
        "ANTIGRAVITY_",
        "AGY_",
        "GOOGLE_",
        "CLOUDSDK_",
        "CODEX_",
        "DEEPSEEK_",
        "LINY_CLAUDE_HOST",
    )
    env = {
        k: os.environ[k]
        for k in os.environ
        if k == "CODEX_HOME" or not k.upper().startswith(excluded)
    }
    if _codex_home.get():
        env["CODEX_HOME"] = _codex_home.get()
    env.update(PATH=_path(), PWD=str(workspace), NO_COLOR="1")
    if getattr(sys, "frozen", False):
        # A provider can retain a service process across multiple engine lifetimes.
        env["PYINSTALLER_RESET_ENVIRONMENT"] = "1"
    return env


def _stop(process):
    # The unreaped session leader pins this process-group ID even if it exits
    # before its children. Never signal a PID loaded from a checkpoint.
    if process.returncode is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
        time.sleep(0.20)
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Darwin also returns EPERM when only zombies remain in a group.
        # Reap the leader or signal our own still-live child directly.
        with suppress(ProcessLookupError):
            process.kill()
    process.wait()


def _execute(
    argv,
    cwd,
    cancelled,
    *,
    stdin=None,
    line=None,
    timeout=None,
    include_stderr=False,
    redirect=None,
    extra=None,
):
    """Drain stdout without blocking cancellation on a partial line or silent CLI."""
    if cancelled():
        raise _Cancelled
    deadline = time.monotonic() + timeout if timeout else None
    buffer = bytearray()
    with ExitStack() as stack:
        source = stack.enter_context(stdin.open("rb")) if stdin else subprocess.DEVNULL
        process = subprocess.Popen(
            argv,
            cwd=cwd,
            env=_environment(cwd) | (extra or {}),
            stdin=source,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT if include_stderr else subprocess.DEVNULL,
            start_new_session=True,
            bufsize=0,
        )
        stack.callback(_stop, process)
        output = stack.enter_context(process.stdout)
        reader = stack.enter_context(selectors.DefaultSelector())
        reader.register(output, selectors.EVENT_READ)
        eof = False
        while True:
            if cancelled():
                raise _Cancelled
            if redirect is not None and redirect():
                # ExitStack reaps this process group before its session is resumed.
                return None, b""
            if deadline is not None and time.monotonic() >= deadline:
                raise _StatusTimeout(buffer)
            if eof:
                try:
                    code = process.wait(timeout=0.08)
                    break
                except subprocess.TimeoutExpired:
                    continue
            if not reader.select(0.08):
                # An inherited pipe may outlive its CLI. Peek without reaping
                # so cancellation can still target the original group safely.
                if os.waitid(
                    os.P_PID, process.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT
                ) and not reader.select(0):
                    eof = True
                continue
            piece = os.read(output.fileno(), 65536)
            if not piece:
                eof = True
                continue
            buffer.extend(piece)
            if line:
                while (end := buffer.find(b"\n")) >= 0:
                    line(bytes(buffer[:end]))
                    del buffer[: end + 1]
                    if cancelled():
                        raise _Cancelled
        if line and buffer:
            line(bytes(buffer))
        return code, bytes(buffer)


def _check(exe, args, cancelled, *, combined=False, timeout=8):
    code, raw = _execute(
        [exe, *args], Path.home(), cancelled, timeout=timeout, include_stderr=combined
    )
    return code, ANSI.sub("", raw.decode("utf-8", "replace"))


def _codex_models(exe, cancelled):
    home = Path(_codex_home.get() or os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    try:
        rows = _codex_rows(json.loads((home / "models_cache.json").read_bytes()))
        if rows:
            return rows
    except (OSError, ValueError):
        pass
    code, raw = _check(exe, ["debug", "models", "--bundled"], cancelled)
    return _codex_rows(json.loads(raw)) if code == 0 else []


def _codex_rows(catalog):
    rows = []
    models = catalog.get("models") if isinstance(catalog, dict) else None
    if not isinstance(models, list):
        return []
    for item in models:
        if not isinstance(item, dict) or item.get("visibility") != "list":
            continue
        name = item.get("slug")
        if (
            not isinstance(name, str)
            or not MODEL.fullmatch(name)
            or "claude" in name.lower()
        ):
            continue
        efforts = []
        levels = item.get("supported_reasoning_levels")
        for level in levels if isinstance(levels, list) else []:
            key = level.get("effort") if isinstance(level, dict) else level
            if key in EFFORTS and key not in efforts:
                efforts.append(key)
        label = item.get("display_name")
        title = label if isinstance(label, str) and label.strip() else name
        row = dict(id=name, alias="", title=title, efforts=efforts)
        tiers = item.get("service_tiers")
        legacy = item.get("additional_speed_tiers")
        if isinstance(tiers, list):
            row["supportsFast"] = any(
                isinstance(tier, dict) and tier.get("id") == "priority" for tier in tiers
            )
        elif isinstance(legacy, list):
            row["supportsFast"] = "fast" in legacy
        rows.append(row)
    return rows


def _agy_rows(raw):
    rows = {}
    efforts = list(providers.get("agy").efforts)
    for line in raw.splitlines():
        parts = re.split(r"\s+", line.strip(), maxsplit=1)
        name, label = parts[0], parts[-1]
        if _gemini(name) and "claude" not in label.lower():
            rows.setdefault(name, dict(id=name, alias="", title=label, efforts=efforts))
    return list(rows.values())


def _grok_rows(raw):
    rows = {}
    for line in raw.splitlines():
        match = re.fullmatch(
            r"\s*[*-]?\s*(grok[\w.+-]*)(?:\s+\(default\))?\s*", line, re.I
        )
        if match and MODEL.fullmatch(match.group(1)):
            name = match.group(1)
            rows.setdefault(name, dict(id=name, alias="", title=name, efforts=[]))
    return list(rows.values())


def _gemini(name):
    return (
        name.startswith("gemini-")
        and "claude" not in name.lower()
        and MODEL.fullmatch(name)
    )


def _account(provider, exe, cancelled):
    return _protocol(provider).account(exe, cancelled)


def _codex_login(exe, cancelled, *, include_plan=False):
    code, raw = _check(exe, ["login", "status"], cancelled, combined=True)
    _check_key("codex", raw)
    if AUTH_FAILURE.search(raw):
        raise _LoginProblem("signedOut", LOGIN["codex"])
    recognized = code == 0 and CHATGPT.search(raw)
    if cancelled():
        raise _Cancelled
    plan = _codex_plan(exe) if include_plan or not recognized else None
    if plan is None and not recognized:
        raise _LoginProblem("unknown", "未确认 ChatGPT 登录状态。" + LOGIN["codex"])
    return plan or ""


def _codex_account(exe, cancelled):
    _codex_login(exe, cancelled)
    return []


def _codex_plan(exe):
    # Ask the official client for account metadata, never for a token.
    # Older CLIs that lack account/read still have a working login status.
    import quota

    try:
        response = quota._rpc_account(
            exe, "account/read", timeout=5, refreshToken=False
        )
        result = response.get("result") if isinstance(response, dict) else None
        if not isinstance(result, dict) or "account" not in result:
            return None
        account = result["account"]
        if account is None:
            raise _LoginProblem("signedOut", LOGIN["codex"])
        if not isinstance(account, dict):
            return None
        if account.get("type") == "apiKey":
            raise _LoginProblem("key", "检测到 API 密钥模式。" + LOGIN["codex"])
        if account.get("type") != "chatgpt":
            raise _LoginProblem("unknown", "Codex 未使用 ChatGPT 账号登录。")
        tier = _plan(
            account.get("planType"),
            (
                "Free",
                "Go",
                "Plus",
                "Pro",
                "ProLite",
                "ProMax",
                "Team",
                "Business",
                "Self_Serve_Business_ProLite",
                "Self_Serve_Business_Usage_Based",
                "Ent26",
                "HC_Consumption",
                "Law",
                "Finserv",
                "Enterprise_CBP_Automation",
                "Enterprise_CBP_Usage_Based",
                "Enterprise",
                "Edu",
                "Edu_Plus",
                "Edu_Pro",
                "Sci",
                "Sci_Plus",
            ),
        )
        return tier.replace("_", " ")
    except (OSError, ValueError, TypeError, RecursionError):
        return None


def _plan(value, names):
    if not isinstance(value, str):
        return ""
    return next((s for s in names if s.lower() == value.lower()), "")


def _grok_commands(exe, cancelled):
    import quota_grok

    status, raw = _check(exe, ["--help"], cancelled, combined=True)
    commands = quota_grok._commands(raw)
    # Unrecognized positional arguments are prompts on some CLI versions.
    if status or "models" not in commands:
        raise PublicError("该命令未提供 Grok Build 模型查询，请检查安装的 CLI 版本。")
    return commands


def _grok_identity(raw):
    # Read only a positive, explicit login indication. Neither an auth URL
    # nor a suggestion to use "grok login --oauth" proves an active account.
    if re.search(
        r"(?im)^\s*(?:(?:logged in|authenticated) (?:using|with|via)|"
        r"auth(?:entication)?(?: mode| method)?\s*:)\s+(?:Grok\s+)?OAuth\b",
        raw,
    ):
        return "official", ""
    with suppress(ValueError, RecursionError):
        data = json.loads(raw[raw.find("{") : raw.rfind("}") + 1])
        if isinstance(data, dict):
            if data.get("authenticated") is False or data.get("loggedIn") is False:
                raise _LoginProblem("signedOut", LOGIN["grok"])
            if data.get("authMethod") in ("api_key", "apiKey"):
                raise _LoginProblem("key", "检测到 API 密钥模式。" + LOGIN["grok"])
            if (
                data.get("authenticated") is True or data.get("loggedIn") is True
            ) and data.get("authMethod") == "oauth":
                return "official", _grok_plan(data)
    return "unknown", ""


def _grok_plan(data):
    return _plan(
        data.get("plan"),
        (
            "Free",
            "Plus",
            "Premium",
            "Super",
            "Ultra",
            "SuperGrok",
            "SuperGrok Heavy",
            "Hobby",
            "Start",
            "Pro",
            "Pro+",
            "Team",
            "Teams",
            "Business",
            "Enterprise",
        ),
    )


def _grok_status(exe, cancelled, commands):
    import quota_grok

    if "auth" in commands:
        status, raw = _check(exe, ["auth", "--help"], cancelled, combined=True)
        if not status and "status" in quota_grok._commands(raw):
            status, raw = _check(exe, ["auth", "status"], cancelled, combined=True)
            _check_key("grok", raw)
            if quota_grok._needs_login(raw):
                raise _LoginProblem("signedOut", LOGIN["grok"])
            identity = _grok_identity(raw)
            if not status and identity[0] == "official":
                return identity
    if "usage" in commands:
        code, raw = _check(exe, ["usage", "--json"], cancelled, combined=True)
        _check_key("grok", raw)
        if quota_grok._needs_login(raw):
            raise _LoginProblem("signedOut", LOGIN["grok"])
        identity = _grok_identity(raw)
        if code == 0 and identity[0] == "official":
            return identity
        if code == 0 and quota_grok._parse(raw)["status"] == "ok":
            data = json.loads(raw[raw.find("{") : raw.rfind("}") + 1])
            # A recognized plan window is a subscription signal. Never guess
            # the actual tier from a balance or a list of model names.
            return "official", _grok_plan(data)
    return "unknown", ""


def _grok_account(exe, cancelled, commands=None, report=None):
    import quota_grok

    if commands is None:
        _grok_commands(exe, cancelled)
    code, raw = _check(exe, ["models"], cancelled, combined=True)
    _check_key("grok", raw)
    if quota_grok._needs_login(raw):
        raise _LoginProblem("signedOut", LOGIN["grok"])
    state, plan = _grok_identity(raw)
    if code != 0:
        raise PublicError("未能读取 Grok Build 模型，请检查本机登录和网络。")
    if report is not None and state == "official":
        report["authState"] = state
        report["plan"] = plan or report["plan"]
    rows = _grok_rows(raw)
    if not rows:
        raise PublicError("Grok Build 暂未返回可用的模型。")
    return rows


def _agy_status(exe, cancelled):
    # Never call a login command unless this CLI advertises a read-only flag.
    code, help_text = _check(exe, ["login", "--help"], cancelled, combined=True)
    if code or not re.search(r"(?m)^\s*--status(?:\s|$)", help_text):
        return "unknown"
    code, raw = _check(exe, ["login", "--status"], cancelled, combined=True)
    _check_key("agy", raw)
    if _agy_needs_login(raw):
        raise _LoginProblem("signedOut", LOGIN["agy"])
    # Some versions print usage with exit code 0, or fail with 1 while offline.
    return "official" if code == 0 and _AGY_SIGNED_IN.search(raw) else "unknown"


def _agy_account(exe, cancelled):
    # agy models contacts Google even on a warm start. Allow for concurrent usage queries.
    try:
        code, raw = _check(exe, ["models"], cancelled, combined=True, timeout=30)
    except _StatusTimeout as exc:
        if exc.agy_login:
            raise _LoginProblem("signedOut", LOGIN["agy"]) from None
        raise
    _check_key("agy", raw)
    if _agy_needs_login(raw):
        raise _LoginProblem("signedOut", LOGIN["agy"])
    if code != 0:
        if _AGY_NETWORK.search(raw):
            raise _TransientCheck("暂时无法读取 Antigravity 模型，请检查网络。")
        raise PublicError("未能读取 Google Antigravity 模型，请检查本机登录和网络。")
    rows = _agy_rows(raw)
    if not rows:
        raise PublicError("Antigravity 暂未返回可用的 Gemini 模型。")
    return rows


def _cached_gemini(stage):
    # The client already retains the last successful probe alongside Runs/.
    if stage.parent.name != "Runs":
        return ""
    try:
        library = json.loads((stage.parent.parent / "Library.json").read_bytes())
        agents = library.get("agents") if isinstance(library, dict) else None
        if not isinstance(agents, list):
            return ""
        for agent in agents:
            if not isinstance(agent, dict) or agent.get("id") != "agy":
                continue
            default, rows = agent.get("defaultModel"), agent.get("models")
            if (
                not isinstance(default, str)
                or not _gemini(default)
                or not isinstance(rows, list)
            ):
                return ""
            for row in rows:
                if isinstance(row, dict) and row.get("id") == default:
                    title = row.get("title")
                    if isinstance(title, str) and "claude" not in title.lower():
                        return default
                    return ""
    except (OSError, ValueError, RecursionError):
        pass
    return ""


def _agy_model(exe, stage, model, cancelled):
    if model and not _gemini(model):
        raise PublicError("Antigravity 使用 Gemini，Claude 请通过 Claude Code 调用。")
    try:
        rows = _account("agy", exe, cancelled)
    except _TransientCheck:
        if cancelled():
            raise _Cancelled from None
        # The selected id has already passed _gemini. The official CLI still
        # enforces account and model access on the single invocation below.
        fallback = model or _cached_gemini(stage)
        if fallback:
            return fallback
        raise PublicError(
            "Antigravity 模型列表暂时不可用，本轮未发送。请刷新或选择具体的 Gemini 模型。"
        ) from None
    if model and model not in {row["id"] for row in rows}:
        raise PublicError("所选 Gemini 模型当前不可用，请重新选择。")
    return model or rows[0]["id"]


def probe(provider: str) -> dict:
    """Report only user-facing models and a sanitized login verdict."""
    report = dict(
        id=provider,
        title="未知智能体",
        available=False,
        version="",
        message="",
        models=[],
        defaultModel="",
        authState="unknown",
        plan="",
    )

    def checking():
        return False

    try:
        protocol = _protocol(provider)
        report["title"] = providers.get(provider).title
        exe = _binary(provider)
        _, version = _check(
            exe, ["--version"], checking, combined=protocol.combined_version
        )
        match = re.search(r"\b\d+\.\d+\.\d+(?:[-+][\w.-]+)?\b", version)
        if match:
            report["version"] = match.group(0)
        commands = None
        if provider == "grok":
            commands = _grok_commands(exe, checking)
        try:
            if provider == "agy":
                report["authState"] = _agy_status(exe, checking)
            elif provider == "grok":
                report["authState"], report["plan"] = _grok_status(
                    exe, checking, commands
                )
        except (_TransientCheck, OSError, ValueError, TypeError, RecursionError):
            # An optional status/usage API can disappear on a CLI upgrade.
            # A model list can still be useful, but cannot attest a login.
            pass
        if provider == "grok":
            rows = _grok_account(exe, checking, commands, report)
        elif provider == "codex":
            report["plan"] = _codex_login(exe, checking, include_plan=True)
            report["authState"] = "official"
            rows = []
        else:
            rows = _account(provider, exe, checking)
        if protocol.models:
            try:
                rows = protocol.models(exe, checking)
            except (OSError, ValueError, _TransientCheck):
                if provider != "codex":
                    raise
                rows = []
        if report["authState"] == "official":
            name = {"codex": "ChatGPT", "agy": "Google 账号", "grok": "Grok"}[provider]
            plan = " " + report["plan"] if report["plan"] else ""
            separator = "" if provider == "agy" else " "
            message = f"{name}{plan}{separator}已登录" + (
                "。" if rows else "，暂未获取模型目录。"
            )
        elif provider in ("grok", "agy"):
            message = "模型可用，当前 CLI 未确认订阅登录方式。"
        else:
            message = f"{report['title']} 已就绪。"
        report.update(available=True, message=message, models=rows)
        if protocol.default_first and rows:
            report["defaultModel"] = rows[0]["id"]
    except _LoginProblem as exc:
        report.update(authState=exc.state, message=str(exc), plan="")
    except PublicError as exc:
        prefix = "账号已登录。" if report["authState"] == "official" else ""
        report["message"] = prefix + str(exc)
    except (OSError, ValueError, TypeError):
        report["message"] = "暂时无法读取本机智能体信息。"
    return report


def _contents(message, provider, folder):
    content = message.get("message", {}).get("content")
    if not isinstance(content, list):
        raise PublicError("无法读取消息内容。")
    texts, images = [], []
    for part in content:
        if part.get("type") == "text" and isinstance(part.get("text"), str):
            texts.append(part["text"])
        elif part.get("type") == "image":
            adapter = providers.get(provider)
            if not adapter.images:
                raise PublicError(
                    f"{adapter.title} 不支持图片，请移除图片或切换智能体。"
                )
            source = part.get("source") or {}
            ext = {"image/png": "png", "image/jpeg": "jpg"}.get(
                source.get("media_type")
            )
            if source.get("type") != "base64" or not ext:
                raise PublicError("图片附件需要 PNG 或 JPEG 文件。")
            try:
                data = base64.b64decode(source.get("data", ""), validate=True)
            except (ValueError, TypeError):
                raise PublicError("无法读取图片附件。") from None
            signature = b"\x89PNG\r\n\x1a\n" if ext == "png" else b"\xff\xd8\xff"
            if not data.startswith(signature):
                raise PublicError("图片附件与声明的格式不同。")
            # Only this subdirectory is shared with Antigravity, never the
            # prompt file, event journal or the rest of the private stage.
            shared = folder / "images"
            shared.mkdir(mode=0o700, exist_ok=True)
            path = shared / f"image-{len(images)+1}.{ext}"
            path.write_bytes(data)
            path.chmod(0o600)
            images.append(path)
        else:
            raise PublicError("本机智能体不支持这类附件。")
    return "\n\n".join(texts), images


def _command(provider, exe, model, effort, mode, native, prompt, images, folder):
    return _protocol(provider).command(exe, model, effort, mode, native, prompt, images, folder)


def _codex_command(exe, _model, _effort, _mode, native, _prompt, _images, _folder):
    return [exe, "app-server", "--stdio"], None, native


def _agy_command(exe, model, effort, mode, native, prompt, images, folder):
    argv = [exe]
    source = folder / "prompt"
    argv += [
        "--mode",
        {"ask": "plan", "edit": "accept-edits", "agent": "auto"}[mode],
        "--model",
        model,
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
    ]
    if native:
        argv += ["--conversation", native]
    if mode == "edit":
        argv += ["--settings", '{"permissions":{"deny":["command(*)"]}}']
    if images:
        for directory in dict.fromkeys(image.parent for image in images):
            argv += ["--add-dir", str(directory)]
        prompt += (
            "\n\n以下是本轮用户附带的图片。请先逐张用 read_file 的 Path 参数读取原图，再结合图片回答。"
            "这些文件仅供读取，不要移动或编辑它们。\n"
            + "\n".join(str(path) for path in images)
        )
    if effort:
        argv += ["--effort", effort]
    prompt = (
        json.dumps(
            {"event": "user", "message": {"content": prompt}}, ensure_ascii=False
        )
        + "\n"
    )
    source.write_text(prompt, encoding="utf-8")
    source.chmod(0o600)
    return argv, source, native


def _grok_command(exe, model, effort, mode, native, prompt, _images, folder):
    argv = [exe]
    source = folder / "prompt"
    argv += [
        "--output-format",
        "streaming-json",
        "--no-subagents",
        "--permission-mode",
        {"ask": "plan", "edit": "acceptEdits", "agent": "auto"}[mode],
        "--prompt-file",
        str(source),
    ]
    if native:
        argv += ["--resume", native]
    else:
        native = str(uuid.uuid4())
        argv += ["--session-id", native]
    if model:
        argv += ["--model", model]
    if effort:
        argv += ["--reasoning-effort", effort]
    # Grok accepts the permission modes above without enforcing them, and its
    # "monitor" runs commands past every permission rule. So name the tools that
    # these modes get. Liny's own tools stay available.
    if mode == "ask":
        argv += ["--tools", "read_file,list_dir,grep"]
    elif mode == "edit":
        argv += ["--tools", "read_file,list_dir,grep,search_replace", "--allow", "Edit"]
    source.write_text(prompt, encoding="utf-8")
    source.chmod(0o600)
    return argv, None, native


def _codex(argv, workspace, stage, options, stream, prompt, images, cancelled):
    with ExitStack() as stack:
        if cancelled():
            return
        process = subprocess.Popen(
            argv,
            cwd=workspace,
            env=_environment(workspace),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            bufsize=0,
        )
        stack.enter_context(process.stdin)
        stack.enter_context(process.stdout)
        stack.callback(_stop, process)
        codex_rpc.run(
            process,
            stream,
            workspace,
            stage,
            options,
            prompt,
            images,
            cancelled,
        )
        if not cancelled():
            stream.finish(0)


def _guidance(items, provider, folder, images, *, structured=False):
    parts = [
        "以下是用户在本轮任务中追加的引导，请按顺序结合原任务处理，以最新要求为准。"
        "继续使用当前工作副本，先核对已有进度，不要重复已完成的操作。"
    ]
    if structured:
        parts.clear()
    for mid, message in items:
        private = folder / mid
        private.mkdir(mode=0o700)
        text, attached = _contents(message, provider, private)
        if structured and message.get("version") == 1:
            text = message["user"]["text"]
        parts.append(text)
        images.extend(attached)
    return "\n\n".join(parts)


def _reply_limit(protocol, provider, model, request):
    """Let this round's material through a CLI that cuts tool results short.

    The variable covers every tool, so ask for no more than the round needs. The
    minimum leaves room for a full history lookup.
    """
    if not protocol.reply_env:
        return {}
    size = len(json.dumps(request["context"], ensure_ascii=False).encode()) + 4096
    most = providers.reply_chars(provider, model) * 3
    return {protocol.reply_env: str(min(max(size, 48_000), most))}


def _segment(argv, source, workspace, stream, inbox, pending, cancelled, extra=None):
    """Run until the next change of direction, or seal the completed job."""
    incoming = []

    def line(raw):
        stream.line(raw)
        # A CLI process starting up is not proof it accepted the user input.
        # Require the original native ID and progress on this invocation.
        if pending and _accepted(stream):
            for mid, _ in pending:
                stream.emit(dict(type="steer_ack", id=mid, accepted=True))
            pending.clear()

    def redirect():
        # Let a command in progress settle before redirecting the model.
        if _accepted(stream) and not stream.result and not stream.busy():
            incoming.extend(inbox.drain())
        return bool(incoming)

    code, _ = _execute(
        argv, workspace, cancelled, stdin=source, line=line, redirect=redirect, extra=extra
    )
    if cancelled():
        raise _Cancelled
    if code is None:
        # Include any further input received while reaping the previous CLI.
        incoming.extend(inbox.drain())
        return incoming
    if code or stream.failed or not stream.native or not stream.result:
        stream.finish(code)  # Report the original error without retrying.
    return inbox.drain(final=True)


def _accepted(stream):
    return bool(
        stream.native
        and not stream.failed
        and (stream.user_input or stream.tools or stream.texts or stream.result)
    )


def run(
    workspace: Path,
    stage: Path,
    message: dict,
    options: dict,
    emit: Callable[[dict], None],
    cancelled: Callable[[], bool],
) -> None:
    """Resolve the identity before the first CLI call, including login checks."""
    account = options.get("codexAccount") if options.get("provider") == "codex" else None
    if account:
        # Real turns are staged under <library>/Runs/<jid>.
        with codex_profile(Path(stage).parent.parent, account):
            return _run_turn(workspace, stage, message, options, emit, cancelled)
    return _run_turn(workspace, stage, message, options, emit, cancelled)


def _run_turn(workspace, stage, message, options, emit, cancelled):
    """Run one turn, without retrying a model invocation or echoing CLI diagnostics."""
    provider = options.get("provider")
    try:
        if cancelled():
            return
        protocol = _protocol(provider)
        adapter = providers.get(provider)
        exe = _binary(provider)
        model = options.get("model") or ""
        effort = options.get("effort") or ""
        mode = options.get("mode", "edit")
        native = options.get("native") or ""
        if mode not in adapter.modes:
            raise PublicError("请选择问答、编辑或开发模式。")
        if model and not MODEL.fullmatch(model):
            raise PublicError("本机模型名称格式不正确。")
        if effort and effort not in adapter.efforts:
            raise PublicError("本机模型的思考强度无效。")
        if "claude" in model.lower():
            raise PublicError("Claude 模型请通过 Claude Code 使用。")
        if not adapter.resume and (native or options.get("resume")):
            raise PublicError("当前智能体不支持原生续聊。")
        if options.get("resume") and not native:
            raise PublicError("缺少本机原生会话编号，无法继续原对话。")
        if native:
            try:
                native = str(uuid.UUID(native))
            except ValueError:
                raise PublicError("本机原生会话编号格式不正确。") from None
        tmp = stage / ".local" / "tmp"
        tmp.mkdir(mode=0o700, parents=True, exist_ok=True)
        with TemporaryDirectory(
            dir=tmp, ignore_cleanup_errors=True
        ) as private, ExitStack() as stack:
            folder = Path(private)
            text, images = _contents(message, provider, folder)
            if options.get("request"):
                text = options["request"]["user"]["text"]
            if protocol.prepare:
                model = protocol.prepare(exe, stage, model, cancelled)
            else:
                _account(provider, exe, cancelled)
            prompt = (
                ""
                if protocol.rpc
                else "role=worker。请直接完成本轮任务，不要委派给其他智能体。"
            )
            if mode == "edit" and not protocol.rpc:
                prompt += "本轮为编辑模式，只使用文件读写与补丁工具，不运行终端命令。"
            servers = (
                mcp_hub.services(stage.parent.parent, provider)
                if providers.supports_mcp(provider, mode) and protocol.injection
                else []
            )
            request = options.get("request")
            internal = bool(request and request["capabilities"].get("internal_tools") and protocol.injection)
            service, extra = {}, {}
            if request:
                prompt = ""
                if internal:
                    extra = _reply_limit(protocol, provider, model, request)
                    import control_bridge
                    identity = options["control_identity"]
                    service = dict(internal=control_bridge.worker_handle,
                                   binding=lambda: dict(identity, call_id=uuid.uuid4().hex),
                                   policy=dict(mode=mode, capabilities=request["capabilities"],
                                               instructions=request["runtime"]["instructions"] if provider == "agy" else ""))
            if servers or internal:
                hub = stack.enter_context(mcp_hub.Session(servers, **service))
                if not request:
                    prompt += hub.hint()
            inbox = Inbox(stage)
            pending = [] if protocol.rpc else inbox.drain()
            permissions = []
            started = time.monotonic()
            turns = 0
            usage = {}
            for segment in count():
                if cancelled():
                    return
                if pending:
                    guidance = _guidance(pending, provider, folder, images, structured=bool(request))
                    text = text + "\n\n" + guidance if text else guidance
                user = prompt + "\n\n" + text if prompt else text
                separate_images = request and provider == "agy" and images
                argv, source, native = _command(
                    provider, exe, model, effort, mode, native, user, [] if separate_images else images, folder
                )
                if separate_images:
                    if not internal:
                        raise PublicError("此版本的 Antigravity 需要内部工具读取图片附件。")
                    for directory in dict.fromkeys(path.parent for path in images):
                        argv += ["--add-dir", str(directory)]
                    hub.policy["instructions"] = request["runtime"]["instructions"] + "用 read_file 读取图片附件：" + "\n".join(map(str, images))
                if request and provider == "grok":
                    argv += ["--rules", request["runtime"]["instructions"]]
                if (servers or internal) and not segment:
                    command, args = hub.client()
                    limits = {"internal_session": True} if internal else None
                    argv = mcp_inject.inject(provider, argv, command, args, folder, capability=limits)
                    active = stack.enter_context(
                        mcp_inject.project(provider, workspace, folder)
                    )
                    if active and (mode == "agent" or protocol.injection.asks_always):
                        permissions = mcp_inject.permissions(provider)
                    elif internal and not active:
                        emit({"type": "control_notice", "message": "项目已有工具配置或配置不可用，未启用内部调度。"})
                        if request["runtime"]["role"] in ("worker", "planner"):
                            raise PublicError("内部调度不可用，无法获取该席位的分工。")
                stream = Stream(
                    provider,
                    model,
                    native,
                    emit,
                    images if protocol.verify_images else (),
                    prefix=f"resume-{segment}-" if segment else "",
                )
                if protocol.rpc:
                    return protocol.rpc(
                        argv, workspace, stage, options, stream, user, images, cancelled
                    )
                pending = _segment(
                    argv + permissions,
                    source,
                    workspace,
                    stream,
                    inbox,
                    pending,
                    cancelled,
                    extra,
                )
                if stream.result:
                    turns += stream.result["num_turns"]
                    for key, value in stream.result["usage"].items():
                        usage[key] = usage.get(key, 0) + value
                if not pending:
                    if segment:
                        stream.result.update(
                            num_turns=turns,
                            usage=usage,
                            duration_ms=int((time.monotonic() - started) * 1000),
                        )
                    stream.finish(0)
                    return
                # Keep this job, workspace, native session and unread images.
                # The next CLI receives only the new instructions.
                native, text, images = stream.native, "", sorted(stream.images)
    except _Cancelled:
        return
    except PublicError:
        raise
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        raise PublicError("本机命令运行异常，请检查命令行工具和项目目录。") from None
