"""M2 automatic model fallback with structured, sourced handover context.

The engine keeps the preferred provider/model as configured by the project or
Bot.  When a turn stops because of a quota limit, a service outage or an
interrupted answer, this module picks the next compatible model from the
configured order, carries the preserved workspace and deduped partial work
forward as structured ``{source, kind, data}`` context items (never splicing
handover instructions into the real user message), and records who actually
finished the task and which cost source paid for it.

Old tasks without ``modelFallback`` keep the original behaviour.
"""

from __future__ import annotations

import contextlib
import copy
import hashlib
import json
import re
import shutil
import time
from pathlib import Path

import frames
import provider_cli
import provider_registry as providers

TRIGGERS = ("quota", "outage", "output")
TRIGGER_LABELS = {"quota": "用量限额", "outage": "服务中断", "output": "输出中断"}
TRANSITIONS = (
    "same_platform_resume",
    "platform_switch",
    "failure_retry",
    "internal_continuation",
)
TRANSITION_LABELS = {
    "same_platform_resume": "同平台恢复",
    "platform_switch": "切换平台",
    "failure_retry": "失败重试",
    "internal_continuation": "内部续跑",
}
ORIGIN_LABELS = {
    "user": "用户任务",
    "goal": "持续目标",
    "subagent": "子成员任务",
    "question_followup": "提问答复接续",
    "team": "团队分工任务",
    "internal": "内部续跑",
}
CONTEXT_SOURCE = "model_fallback"
HANDOVER_KIND = "fallback_handover"
PARTIAL_KIND = "fallback_partial_output"

CONFIG_PATH = Path(".liny") / "model-fallback.json"
CONTEXT_RESERVE = 4096
PARTIAL_LIMIT = 4000
TOOL_LIMIT = 20
FILE_LIMIT = 100

_QUOTA = re.compile(
    r"usage[_ -]?limit|rate[_ -]?limit|quota|insufficient|too many requests|\b429\b|"
    r"额度|用量|限额",
    re.I,
)
_OUTAGE = re.compile(
    r"network[_ -]?error|econn|timed? ?out|timeout|service[_ -]?unavailable|"
    r"unavailable|overloaded|\b50[234]\b|连接|网络|服务不可用|模型不可用|模型暂不可用|offline",
    re.I,
)
_OUTPUT = re.compile(
    r"invalid[_ -]?response|interrupt|incomplete|truncat|stream|aborted|"
    r"没有返回结果|中断|输出(?:失败|中断)|半截",
    re.I,
)
_SYNONYMS = {
    "quota": "quota",
    "limit": "quota",
    "usage": "quota",
    "限额": "quota",
    "用量": "quota",
    "额度": "quota",
    "outage": "outage",
    "service": "outage",
    "服务": "outage",
    "服务中断": "outage",
    "output": "output",
    "interrupted": "output",
    "输出": "output",
    "输出中断": "output",
    "输出一半": "output",
}
ENTRY_FIELDS = ("provider", "model", "effort", "account", "costSource", "profile", "label")
ACCOUNT = re.compile(r"[0-9a-f]{32}")

_CAP_ALIASES = {
    "instructions": "instructions",
    "independent_instructions": "instructions",
    "independentInstructions": "instructions",
    "system_instructions": "instructions",
    "systemInstructions": "instructions",
    "developer_instructions": "instructions",
    "developerInstructions": "instructions",
    "native_questions": "native_questions",
    "nativeQuestions": "native_questions",
    "internal_tools": "internal_tools",
    "internalTools": "internal_tools",
    "structured_tasks": "structured_tasks",
    "structuredTasks": "structured_tasks",
    "attachments": "attachments",
    "images": "images",
    "tools": "tools",
    "mcp": "mcp",
    "resume": "resume",
    "steering": "steering",
}
_CAP_MISSING_LABELS = {
    "tools": "不支持工具与改动写入",
    "images": "不支持图片",
    "attachments": "不支持附件",
    "mcp": "不支持工具服务",
    "instructions": "不支持独立指令通道",
    "native_questions": "不支持原生提问",
    "internal_tools": "不支持内部调度工具",
    "structured_tasks": "不支持结构化任务通道",
    "resume": "不支持会话恢复",
    "steering": "不支持中途引导",
}
_CAP_UNKNOWN_LABELS = {
    "instructions": "未声明独立指令通道能力",
    "native_questions": "未声明原生提问能力",
    "internal_tools": "未声明内部调度工具能力",
    "structured_tasks": "未声明结构化任务通道能力",
    "attachments": "未声明附件能力",
    "resume": "未声明会话恢复能力",
    "steering": "未声明中途引导能力",
}
_INTERNAL_ORIGINS = frozenset(
    {"internal", "goal", "subagent", "continuation", "system", "team", "question_followup"}
)


# ---------------------------------------------------------------------------
# Configuration: project defaults with optional per-Bot overrides.


def configure(msg, project):
    """Return the new turn fields, or an empty dict when nothing is configured."""
    policy = resolve(msg, project)
    return {"modelFallback": policy} if policy else {}


def resolve(msg, project):
    """Read project file and message overrides, Bot config wins over project."""
    bot_id = str(msg.get("botID") or "").strip()
    merged = {}
    source = ""

    raw_file = _read_config(project)
    if raw_file is not None:
        project_raw = raw_file.get("project", raw_file.get("default", raw_file))
        if _merge(merged, project_raw):
            source = "project"
        if bot_id:
            bots = raw_file.get("bots") if isinstance(raw_file.get("bots"), dict) else {}
            if _merge(merged, bots.get(bot_id)):
                source = "bot"

    message_project = msg.get("modelFallback")
    if isinstance(message_project, dict):
        if _merge(merged, message_project):
            source = "project"
        if bot_id:
            bots = message_project.get("bots")
            if isinstance(bots, dict) and _merge(merged, bots.get(bot_id)):
                source = "bot"

    if _merge(merged, msg.get("botFallback")):
        source = "bot"

    if merged.get("enabled") is False:
        return None
    order = [
        entry
        for entry in (_normal_entry(row) for row in (merged.get("order") or []))
        if entry
    ]
    if not order:
        return None
    return {
        "order": order,
        "triggers": _normal_triggers(merged.get("triggers")),
        "source": source or "project",
    }


def _read_config(project):
    try:
        path = Path(project) / CONFIG_PATH
        if not path.is_file():
            return None
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    if isinstance(data.get("modelFallback"), dict):
        return data["modelFallback"]
    return data


def _merge(into, raw):
    """Merge the three policy fields.  False means this layer changed nothing."""
    if not isinstance(raw, dict):
        return False
    changed = False
    if "order" in raw:
        order = raw.get("order")
        if isinstance(order, list):
            into["order"] = order
            changed = True
        elif order is None:
            into["order"] = []
            changed = True
    if "triggers" in raw:
        into["triggers"] = raw.get("triggers")
        changed = True
    if "enabled" in raw:
        into["enabled"] = raw.get("enabled")
        changed = True
    return changed


def _normal_entry(row):
    if not isinstance(row, dict):
        return None
    provider = row.get("provider") or row.get("id")
    if not isinstance(provider, str) or not provider.strip():
        return None
    entry = {"provider": provider.strip()}
    for key in ENTRY_FIELDS:
        if key in ("provider",):
            continue
        value = row.get(key)
        if isinstance(value, str) and value.strip():
            entry[key] = value.strip()
    for key in ("codexAccess", "codexFast"):
        if isinstance(row.get(key), bool):
            entry[key] = row[key]
    account = row.get("codexAccount") or row.get("account")
    if isinstance(account, str) and account.strip():
        entry["account"] = account.strip()
    return entry


def _normal_triggers(raw):
    if raw is None:
        return list(TRIGGERS)
    if isinstance(raw, dict):
        items = [key for key, value in raw.items() if value]
    elif isinstance(raw, str):
        items = [raw]
    elif isinstance(raw, list):
        items = raw
    else:
        return list(TRIGGERS)
    result = []
    for item in items:
        text = str(item).strip()
        name = _SYNONYMS.get(text.lower(), _SYNONYMS.get(text))
        if name and name not in result:
            result.append(name)
    return result


# ---------------------------------------------------------------------------
# Identity and capability checks.


def _norm_account(account):
    text = str(account or "").strip()
    return "" if text in ("", "default") else text


def _short(ident):
    return {
        "provider": ident.get("provider", ""),
        "model": ident.get("model", ""),
        "account": ident.get("account", ""),
        "effort": ident.get("effort", ""),
    }


def _current(t):
    return {
        "provider": str(t.get("provider") or ""),
        "model": str(t.get("model") or ""),
        "account": str(t.get("codexAccount") or ""),
        "effort": str(t.get("effort") or ""),
        "profile": str(t.get("_fallbackProfile") or ""),
        "botID": str(t.get("botID") or ""),
        "botName": str(t.get("botName") or ""),
        "codexAccess": t.get("codexAccess"),
        "codexFast": t.get("codexFast"),
    }


def _entry_identity(entry, t):
    provider = str(entry.get("provider") or "")
    model = str(entry.get("model") or (t.get("model") if provider == t.get("provider") else "") or "")
    if "account" in entry:
        account = str(entry.get("account") or "")
    elif provider == "codex":
        account = str(t.get("codexAccount") or "")
    else:
        account = ""
    return {
        "provider": provider,
        "model": model,
        "account": account,
        "effort": str(entry.get("effort") or t.get("effort") or ""),
        "profile": str(entry.get("profile") or ""),
    }


def _key(ident):
    return (
        ident.get("provider", ""),
        ident.get("model", ""),
        _norm_account(ident.get("account", "")),
    )


def _label(ident):
    text = f"{ident.get('provider', '')}/{ident.get('model', '')}".strip("/")
    account = _norm_account(ident.get("account") or "")
    if account:
        text += f"@{account}"
    return text


def _state(t):
    value = t.get("fallback")
    if isinstance(value, dict):
        value.setdefault("tried", [])
        value.setdefault("history", [])
        value.setdefault("skipped", [])
        return value
    state = {
        "preferred": {k: v for k, v in _current(t).items() if k != "profile"},
        "tried": [_short(_current(t))],
        "history": [],
        "skipped": [],
        "paused": None,
        "exhausted": False,
        "actual": None,
        "completedBy": "",
    }
    t["fallback"] = state
    return state


def _effort(requested, adapter):
    levels = tuple(getattr(adapter, "efforts", ()) or ())
    if not levels:
        return ""
    if not requested:
        return levels[0]
    if requested in levels:
        return requested
    all_levels = tuple(getattr(provider_cli, "EFFORTS", ()) or ())
    order = {name: index for index, name in enumerate(all_levels)}
    target = order.get(requested, len(all_levels))

    def rank(name):
        index = order.get(name, len(all_levels))
        return (abs(index - target), 0 if index <= target else 1, index)

    return sorted(levels, key=rank)[0]


def _account_ok(engine, adapter, provider, account):
    if provider != "codex":
        return True, ""
    if not account or account == "default":
        return True, ""
    if not ACCOUNT.fullmatch(account):
        return False, "账号身份格式无效"
    try:
        folder = engine.root / "CodexAccounts" / account
        if not folder.is_dir():
            return False, "缺少对应账号目录"
    except OSError:
        return False, "无法读取账号目录"
    return True, ""


def _provider_capabilities(provider, adapter):
    """Read both legacy Provider attributes and structured capability declarations."""
    caps = {
        "tools": bool(getattr(adapter, "tools", False)),
        "images": bool(getattr(adapter, "images", False)),
        "attachments": bool(getattr(adapter, "attachments", True)),
        "mcp": bool(getattr(adapter, "mcp", False)),
        "resume": bool(getattr(adapter, "resume", False)),
        "steering": bool(getattr(adapter, "steering", False)),
    }
    extra = None
    reg_caps = getattr(providers, "capabilities", None)
    if callable(reg_caps):
        with contextlib.suppress(Exception):
            extra = reg_caps(provider)
    adapter_caps = getattr(adapter, "capabilities", None)
    if callable(adapter_caps):
        with contextlib.suppress(Exception):
            adapter_caps = adapter_caps()
    for raw in (extra, adapter_caps):
        if not isinstance(raw, dict):
            continue
        for key, value in raw.items():
            if not isinstance(key, str):
                continue
            canon = _CAP_ALIASES.get(key, key)
            if isinstance(value, bool) or value is None:
                caps[canon] = value
    return caps


def _required_capabilities(t):
    raw = t.get("_requiredCapabilities")
    if raw is None:
        raw = t.get("requiredCapabilities")
    required = []
    if isinstance(raw, dict):
        for key, value in raw.items():
            if value and isinstance(key, str) and key.strip():
                required.append(_CAP_ALIASES.get(key.strip(), key.strip()))
    elif isinstance(raw, (list, tuple, set, frozenset)):
        for key in raw:
            if isinstance(key, str) and key.strip():
                required.append(_CAP_ALIASES.get(key.strip(), key.strip()))
    return list(dict.fromkeys(required))


def diagnose_candidate(engine, t, entry, needed):
    """Return structured compatibility and capability diagnostics for one candidate."""
    provider = str(entry.get("provider") or "")
    identity = _entry_identity(entry, t)
    base = {
        "compatible": False,
        "provider": provider,
        "model": identity["model"],
        "account": identity["account"],
        "effort": "",
        "code": "",
        "reason": "",
        "missing": [],
        "degraded": [],
        "budget": 0,
        "needed": int(needed or 0),
        "capabilities": {},
    }
    if not provider:
        return dict(base, code="missing_provider", reason="未指定提供商", missing=["provider"])
    try:
        adapter = providers.get(provider)
    except (ValueError, KeyError):
        return dict(base, code="unknown_provider", reason="未知的提供商", missing=["provider"])
    if provider not in engine.enabled and not (
        getattr(adapter, "custom", False) and provider in engine.profiles
    ):
        return dict(base, code="disabled", reason="未启用或未连接", missing=["enabled"])
    if getattr(adapter, "custom", False) and provider not in engine.profiles:
        return dict(base, code="missing_profile", reason="未配置自定义服务", missing=["profile"])
    if provider == "deepseek" and not getattr(engine, "deepseek_key", ""):
        return dict(base, code="missing_key", reason="缺少服务密钥", missing=["deepseek_key"])

    caps = _provider_capabilities(provider, adapter)
    hard_errors = []
    soft_degraded = []

    mode = str(t.get("mode") or "ask")
    if mode not in tuple(getattr(adapter, "modes", ()) or ()):
        hard_errors.append(("unsupported_mode", f"不支持 {mode} 模式", f"mode:{mode}"))

    needs_tools = mode != "ask" or bool(t.get("files")) or bool(t.get("verificationCommand"))
    if needs_tools and not caps.get("tools", False):
        hard_errors.append(("missing_tools", _CAP_MISSING_LABELS["tools"], "tools"))

    attachments = t.get("attachments") or []
    if any(isinstance(a, dict) and a.get("kind") == "image" for a in attachments):
        if not caps.get("images", False):
            hard_errors.append(("missing_images", _CAP_MISSING_LABELS["images"], "images"))
    if any(isinstance(a, dict) and a.get("kind") != "image" for a in attachments):
        if caps.get("attachments") is False:
            hard_errors.append(("missing_attachments", _CAP_MISSING_LABELS["attachments"], "attachments"))

    if t.get("_mcp") and not caps.get("mcp", False):
        hard_errors.append(("missing_mcp", _CAP_MISSING_LABELS["mcp"], "mcp"))

    for cap_key in _required_capabilities(t):
        value = caps.get(cap_key)
        if value is True:
            continue
        if value is False:
            reason = _CAP_MISSING_LABELS.get(cap_key, f"不支持能力：{cap_key}")
            hard_errors.append((f"missing_{cap_key}", reason, cap_key))
        else:
            reason = _CAP_UNKNOWN_LABELS.get(cap_key, f"未知或未声明的能力：{cap_key}")
            hard_errors.append((f"unknown_{cap_key}", reason, cap_key))

    model = identity["model"]
    if not model or not provider_cli.MODEL.fullmatch(model):
        hard_errors.append(("invalid_model", "缺少或无效的模型", "model"))

    effort = _effort(identity["effort"], adapter)
    if identity["effort"] and not getattr(adapter, "efforts", ()):
        effort = ""
    if identity["effort"] and effort != identity["effort"]:
        soft_degraded.append(
            {
                "capability": "effort",
                "code": "effort_adjusted",
                "reason": f"思考强度已从 {identity['effort']} 调整为 {effort or '默认'}",
            }
        )

    ok, why = _account_ok(engine, adapter, provider, identity["account"])
    if not ok:
        hard_errors.append(("invalid_account", why, "account"))

    budget = providers.context_chars(provider, model) if model else 0
    if budget and needed > budget:
        hard_errors.append(
            (
                "context_overflow",
                f"上下文容量不足（需要 {needed}，可用 {budget}）",
                "context_budget",
            )
        )

    if t.get("_interactive") and not caps.get("steering", False):
        soft_degraded.append(
            {
                "capability": "steering",
                "code": "no_steering",
                "reason": "目标不支持中途引导，续跑期间将停用中途引导",
            }
        )
    if not caps.get("resume", False):
        soft_degraded.append(
            {
                "capability": "resume",
                "code": "no_resume",
                "reason": "目标不支持会话恢复，将按无会话恢复方式续接",
            }
        )
    if caps.get("instructions") is False:
        soft_degraded.append(
            {
                "capability": "instructions",
                "code": "no_instructions",
                "reason": "目标不支持独立指令通道，将按最小上下文降级",
            }
        )
    if caps.get("internal_tools") is False:
        soft_degraded.append(
            {
                "capability": "internal_tools",
                "code": "no_internal_tools",
                "reason": "目标不支持内部调度工具，仅保留自然语言与手动入口",
            }
        )
    if caps.get("native_questions") is False and t.get("questions"):
        soft_degraded.append(
            {
                "capability": "native_questions",
                "code": "no_native_questions",
                "reason": "目标不支持原生提问，将使用持久化待答队列",
            }
        )

    result = dict(
        base,
        budget=int(budget or 0),
        capabilities=caps,
        degraded=soft_degraded,
    )
    if hard_errors:
        result.update(
            compatible=False,
            code=hard_errors[0][0],
            reason="；".join(dict.fromkeys(err[1] for err in hard_errors)),
            missing=list(dict.fromkeys(err[2] for err in hard_errors)),
            effort="",
        )
        return result
    result.update(compatible=True, code="ok", reason="", missing=[], effort=effort)
    return result


def diagnose(engine, t, *, stage=None):
    """Evaluate all configured fallback candidates without mutating turn state."""
    policy = t.get("modelFallback")
    if not isinstance(policy, dict) or not isinstance(policy.get("order"), list):
        return []
    stage = Path(stage) if stage is not None else engine.stage(t)
    carried = carry(engine, t, stage)
    state = t.get("fallback") if isinstance(t.get("fallback"), dict) else {}
    tried = {_key(ident) for ident in (state.get("tried") or [_current(t)])}
    seen_keys = set()
    rows = []
    for entry in policy["order"]:
        ident = _entry_identity(entry, t)
        key = _key(ident)
        if key in seen_keys:
            continue
        seen_keys.add(key)
        if key in tried:
            rows.append(
                {
                    "compatible": False,
                    "provider": ident["provider"],
                    "model": ident["model"],
                    "account": ident["account"],
                    "effort": ident["effort"],
                    "code": "already_tried",
                    "reason": "本次任务已经尝试过",
                    "missing": ["untried"],
                    "degraded": [],
                    "budget": 0,
                    "needed": carried["need"],
                    "capabilities": {},
                }
            )
            continue
        rows.append(diagnose_candidate(engine, t, entry, carried["need"]))
    return rows


def compatible(engine, t, entry, needed):
    """Judge a candidate by capabilities, M1 account identity and context budget."""
    diag = diagnose_candidate(engine, t, entry, needed)
    return diag["compatible"], diag["reason"], diag["effort"]


def _cost_source(entry, adapter, ident):
    configured = entry.get("costSource")
    if isinstance(configured, str) and configured.strip():
        return configured.strip()
    if adapter is not None and getattr(adapter, "quota_source", ""):
        return str(adapter.quota_source)
    title = getattr(adapter, "title", "") if adapter is not None else ""
    account = _norm_account(ident.get("account") or "")
    base = title or ident.get("provider", "")
    return f"{base} · {account}" if account else base


# ---------------------------------------------------------------------------
# Failure classification and deduped carried context.


def classify(why, t, carry_info):
    """Map a runner failure onto the three configured triggers."""
    status = str(why or "")
    detail = " ".join(
        part
        for part in (status, str(t.get("_remoteError") or ""), str(t.get("error") or ""))
        if part
    )
    if _QUOTA.search(detail):
        return "quota"
    if _OUTAGE.search(detail):
        return "outage"
    if status in {"invalid_response", "interrupted"}:
        return "output"
    if _OUTPUT.search(detail):
        return "output"
    if carry_info.get("files") or carry_info.get("partialText"):
        return "output"
    if status == "failed":
        return "outage"
    return None


def _dedup_text_blocks(blocks):
    seen_ids = set()
    seen_texts = set()
    chunks = []
    for block in blocks:
        if not isinstance(block, dict) or block.get("kind") != "text":
            continue
        raw = str(block.get("body") or "")
        norm = raw.strip()
        if not norm:
            continue
        bid = str(block.get("id") or "").strip()
        if bid and bid in seen_ids:
            continue
        if norm in seen_texts:
            continue
        if bid:
            seen_ids.add(bid)
        seen_texts.add(norm)
        chunks.append(norm)
    return "\n".join(chunks).strip()


def _dedup_tool_steps(blocks):
    order = []
    by_key = {}
    for block in blocks:
        if not isinstance(block, dict) or block.get("kind") != "tool":
            continue
        name = str(block.get("name") or "").strip()
        state = str(block.get("state") or "").strip()
        body = str(block.get("body") or "").strip()[:240]
        key = (name, body)
        if key not in by_key:
            step = {"name": name, "state": state, "body": body}
            by_key[key] = step
            order.append(step)
        elif state == "ok" and by_key[key]["state"] != "ok":
            # A previously pending tool step is now confirmed done; never list it twice.
            by_key[key]["state"] = "ok"
    return order


def carry(engine, t, stage):
    """Collect deduped partial answer, finished tool steps and preserved workspace."""
    stage = Path(stage)
    source = None
    for name in ("interrupted-result", "result"):
        candidate = stage / name
        if candidate.is_dir():
            source = candidate
            break
    original = stage / "original"
    base = stage / "base"
    baseline = original if original.is_dir() else base
    if source is not None:
        files = _changed_files(baseline, source)
    elif original.is_dir() and base.is_dir():
        files = _changed_files(original, base)
    else:
        files = []

    blocks = t.get("blocks") if isinstance(t.get("blocks"), list) else []
    partial = _dedup_text_blocks(blocks)
    steps = _dedup_tool_steps(blocks)

    prompt = str(t.get("prompt") or "")
    tool_chars = sum(len(step["body"]) for step in steps)
    resumed_from = (
        source.name
        if source is not None
        else ("base" if original.is_dir() and files else "")
    )
    record = {
        "chars": len(prompt) + len(partial) + tool_chars,
        "promptChars": len(prompt),
        "partialChars": len(partial),
        "partialText": bool(partial),
        "toolChars": tool_chars,
        "toolSteps": steps[:TOOL_LIMIT],
        "files": files[:FILE_LIMIT],
        "resumedFrom": resumed_from,
    }
    return {
        "source": source,
        "files": files,
        "partialText": partial,
        "toolSteps": steps,
        "record": record,
        "need": record["chars"] + CONTEXT_RESERVE,
    }


def _changed_files(base, source):
    files = []
    if source is not None and source.is_dir():
        for path in sorted(source.rglob("*")):
            if path.is_symlink() or not path.is_file():
                continue
            rel = path.relative_to(source)
            text = rel.as_posix()
            if text.startswith(".git/"):
                continue
            before = base / rel
            try:
                if not before.is_file() or before.read_bytes() != path.read_bytes():
                    files.append(text)
            except OSError:
                files.append(text)
    if base.is_dir():
        for path in sorted(base.rglob("*")):
            if path.is_symlink() or not path.is_file():
                continue
            rel = path.relative_to(base)
            text = rel.as_posix()
            if text.startswith(".git/"):
                continue
            if source is None or not (source / rel).exists():
                files.append(text)
    return list(dict.fromkeys(files))


def _detail(status, t):
    t = t or {}
    text = " ".join(
        part
        for part in (str(status or ""), str(t.get("_remoteError") or ""))
        if part
    ).strip()
    if not text:
        return ""
    return frames._diagnostic(text)[:300]


# ---------------------------------------------------------------------------
# Transition classification and structured handover context.


def _turn_origin(t):
    if t.get("_internalContinuation") is True:
        origin = str(t.get("_origin") or "internal").strip()
        return origin if origin in _INTERNAL_ORIGINS else "internal"
    explicit = str(t.get("_origin") or "").strip()
    if explicit in _INTERNAL_ORIGINS:
        return "internal" if explicit in ("continuation", "system") else explicit
    if t.get("_parent"):
        return "subagent"
    goal = t.get("goal")
    if isinstance(goal, dict) and (
        int(goal.get("round") or 1) > 1 or bool(goal.get("previousJID"))
    ):
        return "goal"
    if t.get("questionSource"):
        return "question_followup"
    if t.get("assignment") and t.get("groupID"):
        return "team"
    return "user"


def _same_platform(previous, ident, entry):
    if previous.get("provider") != ident.get("provider"):
        return False
    if ident.get("provider") == "codex":
        if _norm_account(previous.get("account")) != _norm_account(ident.get("account")):
            return False
    prev_profile = str(previous.get("profile") or "")
    next_profile = str(entry.get("profile") or "")
    if (prev_profile or next_profile) and prev_profile != next_profile:
        return False
    return True


def _plan_continuation(
    engine, t, previous, entry, ident, adapter, prev_session, *, internal=None
):
    origin = _turn_origin(t)
    is_internal = bool(internal) if internal is not None else (origin != "user")
    same_platform = _same_platform(previous, ident, entry)
    local = bool(getattr(adapter, "local", True)) if adapter is not None else True
    caps = _provider_capabilities(ident["provider"], adapter) if adapter is not None else {}
    can_resume = bool(caps.get("resume", False))

    cont_resume, cont_native, cont_missing = False, "", list(prev_session["context_turns"])
    continuation_fn = getattr(engine, "continuation", None)
    if callable(continuation_fn):
        with contextlib.suppress(Exception):
            cont_resume, cont_native, cont_missing = continuation_fn(t, local)
            cont_missing = list(cont_missing or [])

    if same_platform:
        if can_resume:
            if local:
                if prev_session["initialized"] and prev_session["native"]:
                    resume = True
                    native_resume = prev_session["native"]
                    resumed_current = True
                    context_turns = []
                elif prev_session["resume"] and prev_session["native_resume"]:
                    resume = True
                    native_resume = prev_session["native_resume"]
                    resumed_current = False
                    context_turns = cont_missing
                elif cont_resume and cont_native:
                    resume = True
                    native_resume = str(cont_native)
                    resumed_current = False
                    context_turns = cont_missing
                else:
                    resume = False
                    native_resume = ""
                    resumed_current = False
                    context_turns = cont_missing
            else:
                if prev_session["initialized"]:
                    resume = True
                    native_resume = ""
                    resumed_current = True
                    context_turns = []
                elif prev_session["resume"] or cont_resume:
                    resume = True
                    native_resume = ""
                    resumed_current = False
                    context_turns = cont_missing
                else:
                    resume = False
                    native_resume = ""
                    resumed_current = False
                    context_turns = cont_missing
        else:
            resume = False
            native_resume = ""
            resumed_current = False
            context_turns = cont_missing
        platform_action = "same_platform_resume" if resume else "failure_retry"
        needs_history_replay = bool(context_turns)
    else:
        platform_action = "platform_switch"
        resumed_current = False
        resume = bool(cont_resume) if can_resume else False
        native_resume = str(cont_native or "") if (local and resume) else ""
        context_turns = cont_missing
        needs_history_replay = bool(context_turns) or (
            not resume and bool(prev_session["resume"] or prev_session["context_turns"])
        )

    transition = "internal_continuation" if is_internal else platform_action
    return {
        "transition": transition,
        "transitionLabel": TRANSITION_LABELS[transition],
        "platformAction": platform_action,
        "platformActionLabel": TRANSITION_LABELS[platform_action],
        "origin": origin,
        "originLabel": ORIGIN_LABELS.get(origin, origin),
        "isInternal": is_internal,
        "samePlatform": same_platform,
        "resumeNativeSession": bool(resume),
        "resumedCurrentAttempt": bool(resumed_current),
        "nativeResume": native_resume,
        "needsHistoryReplay": bool(needs_history_replay),
        "contextTurns": list(dict.fromkeys(context_turns)),
    }


def _fingerprint(value):
    payload = (
        value
        if isinstance(value, str)
        else json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    )
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]


def _handover_summary(plan, ident_from, ident_to, trigger, files, done_steps, pending_steps, has_partial):
    src = _label(ident_from)
    dst = _label(ident_to)
    reason = TRIGGER_LABELS[trigger]
    transition = plan["transition"]
    if transition == "internal_continuation":
        head = (
            f"内部续跑任务（{plan['originLabel']}）原模型 {src} 因{reason}中断，"
            f"已按{plan['platformActionLabel']}交接至 {dst}。"
        )
    elif transition == "same_platform_resume":
        head = f"当前平台 {src} 因{reason}中断，已同平台恢复至 {dst} 继续本轮任务。"
    elif transition == "failure_retry":
        head = f"模型 {src} 因{reason}失败，已执行失败重试（{dst}）。"
    else:
        head = f"上游模型 {src} 因{reason}中断，已切换平台至 {dst} 继续本轮任务。"

    notes = []
    if files:
        notes.append(f"当前工作区已保留 {len(files)} 个改动文件，请基于现有内容继续，不要重复写入")
    if done_steps:
        notes.append(f"已完成 {len(done_steps)} 个工具步骤，不要重复执行")
    if pending_steps:
        notes.append(f"有 {len(pending_steps)} 个未确认完成的步骤需核实")
    if has_partial:
        notes.append("已随独立资料提供中断前的部分输出")
    if plan["samePlatform"] and plan["resumeNativeSession"]:
        notes.append("同平台原生会话已保留先前上下文，无需重复提交历史")
    elif plan["needsHistoryReplay"]:
        notes.append("目标平台无当前原生会话，已标记按需补回先前历史")
    if not notes:
        return head
    return head + " " + "；".join(notes) + "。"


def _build_handover(
    t,
    previous,
    ident,
    effort,
    trigger,
    detail,
    carried,
    plan,
    cost_source,
    resumed_workspace,
    attempt_index,
    retries,
    degraded,
    is_retry,
):
    steps = carried["record"]["toolSteps"]
    done_steps = [dict(step) for step in steps if step.get("state") == "ok"]
    pending_steps = [dict(step) for step in steps if step.get("state") != "ok"]
    files = list(carried["record"]["files"])
    partial_full = carried["partialText"]
    partial_clipped = partial_full[:PARTIAL_LIMIT]
    partial_truncated = len(partial_full) > PARTIAL_LIMIT
    from_short = _short(previous)
    to_short = dict(_short(ident), effort=effort)
    handover_id = _fingerprint(
        {
            "jid": str(t.get("jid") or ""),
            "attempt": attempt_index,
            "retries": retries,
            "from": from_short,
            "to": to_short,
            "transition": plan["transition"],
            "trigger": trigger,
        }
    )
    handover_body = {
        "version": 1,
        "handoverId": handover_id,
        "transition": plan["transition"],
        "transitionLabel": plan["transitionLabel"],
        "platformAction": plan["platformAction"],
        "origin": plan["origin"],
        "isInternal": plan["isInternal"],
        "isRetry": bool(is_retry),
        "samePlatform": plan["samePlatform"],
        "resumeNativeSession": plan["resumeNativeSession"],
        "resumedCurrentAttempt": plan["resumedCurrentAttempt"],
        "needsHistoryReplay": plan["needsHistoryReplay"],
        "contextTurns": list(plan["contextTurns"]),
        "attempt": attempt_index,
        "retries": retries,
        "trigger": trigger,
        "reasonLabel": TRIGGER_LABELS[trigger],
        "detail": detail,
        "from": from_short,
        "to": to_short,
        "costSource": cost_source,
        "resumedWorkspace": bool(resumed_workspace),
        "resumedFrom": carried["record"]["resumedFrom"],
        "preservedFiles": files,
        "completedSteps": done_steps,
        "pendingSteps": pending_steps,
        "hasPartialOutput": bool(partial_clipped),
        "partialChars": len(partial_clipped),
        "doNotRepeat": bool(done_steps or files),
        "degraded": [dict(row) for row in (degraded or [])],
        "summary": _handover_summary(
            plan,
            from_short,
            to_short,
            trigger,
            files,
            done_steps,
            pending_steps,
            bool(partial_clipped),
        ),
    }
    handover_body["fingerprint"] = _fingerprint(handover_body)

    partial_body = None
    if partial_clipped:
        partial_body = {
            "version": 1,
            "handoverId": handover_id,
            "from": from_short,
            "text": partial_clipped,
            "chars": len(partial_clipped),
            "truncated": partial_truncated,
            "fingerprint": _fingerprint(partial_clipped.strip()),
        }
    return {
        "handover": handover_body,
        "partial": partial_body,
    }


def _dedup_context_items(items, existing):
    seen_keys = set()
    seen_handovers = set()
    seen_partial_texts = set()
    for item in existing or ():
        if not isinstance(item, dict):
            continue
        src = item.get("source")
        kind = item.get("kind")
        data = item.get("data")
        if not isinstance(data, dict):
            continue
        fp = data.get("fingerprint")
        if isinstance(fp, str) and fp:
            seen_keys.add((src, kind, fp))
        if src == CONTEXT_SOURCE and kind == HANDOVER_KIND:
            hid = data.get("handoverId")
            if isinstance(hid, str) and hid:
                seen_handovers.add(hid)
        text = data.get("text")
        if isinstance(text, str) and text.strip():
            if kind in {PARTIAL_KIND, "assistant_partial", "partial_output"} or (
                src == "history_store" and data.get("role") == "assistant"
            ):
                seen_partial_texts.add(_fingerprint(text.strip()))
        partial_text = data.get("partialOutput")
        if isinstance(partial_text, str) and partial_text.strip():
            seen_partial_texts.add(_fingerprint(partial_text.strip()))

    result = []
    for item in items:
        src = item["source"]
        kind = item["kind"]
        data = item["data"]
        fp = data.get("fingerprint", "")
        key = (src, kind, fp)
        if fp and key in seen_keys:
            continue
        if kind == HANDOVER_KIND:
            hid = data.get("handoverId", "")
            if hid and hid in seen_handovers:
                continue
            if hid:
                seen_handovers.add(hid)
        if kind == PARTIAL_KIND:
            text_fp = _fingerprint(str(data.get("text") or "").strip())
            if text_fp in seen_partial_texts:
                continue
            seen_partial_texts.add(text_fp)
        if fp:
            seen_keys.add(key)
        result.append(copy.deepcopy(item))
    return result


def handover(t):
    """Return a copy of the active structured handover metadata, or None."""
    payload = t.get("_fallbackHandover")
    if not isinstance(payload, dict) or not isinstance(payload.get("handover"), dict):
        return None
    return copy.deepcopy(payload["handover"])


def context(t, existing=None, *, include_partial=True):
    """Return sourced ``{source, kind, data}`` context items for the active handover.

    Pure and idempotent across repeated calls.  Returns ``[]`` on normal turns
    without an active fallback handover or after ``completed()``.  Pass
    ``existing`` (already-assembled context items) to deduplicate against prior
    handover or history entries.
    """
    payload = t.get("_fallbackHandover")
    if not isinstance(payload, dict) or not isinstance(payload.get("handover"), dict):
        return []
    items = [
        {
            "source": CONTEXT_SOURCE,
            "kind": HANDOVER_KIND,
            "data": payload["handover"],
        }
    ]
    partial = payload.get("partial")
    if include_partial and isinstance(partial, dict) and str(partial.get("text") or "").strip():
        items.append(
            {
                "source": CONTEXT_SOURCE,
                "kind": PARTIAL_KIND,
                "data": partial,
            }
        )
    return _dedup_context_items(items, existing)


def guidance(t):
    """Compatibility shim: handover context is never spliced into user messages.

    Callers should read ``model_fallback.context(t, existing=...)`` and pass it
    through the structured ``context`` channel of the versioned execution request.
    """
    return ""


# ---------------------------------------------------------------------------
# Switching, pausing and recovery.


def _adopt_partial(stage, carried):
    """Use the preserved workspace as the next attempt's base, keeping a baseline."""
    source = carried.get("source")
    if source is None or not Path(source).is_dir():
        return False
    stage = Path(stage)
    base = stage / "base"
    original = stage / "original"
    if base.is_dir() and not original.exists():
        shutil.copytree(base, original)
    if base.exists():
        shutil.rmtree(base)
    shutil.copytree(source, base)
    with contextlib.suppress(OSError):
        if Path(source).name == "interrupted-result":
            mine = stage / "interrupted-result"
            if source == mine:
                shutil.rmtree(mine)
            else:
                shutil.rmtree(source, ignore_errors=True)
        else:
            shutil.rmtree(source, ignore_errors=True)
    result = stage / "result"
    if result.exists():
        shutil.rmtree(result, ignore_errors=True)
    return True


def _reset_attempt(
    engine, t, step="upload", *, resume=False, native_resume="", context_turns=None
):
    runner = engine.route(t)
    if runner is getattr(engine, "runners", None):
        reopen = getattr(runner, "reopen", None)
        if callable(reopen):
            with contextlib.suppress(Exception):
                reopen(t["jid"])
    fields = {
        "_attempted": False,
        "_offset": 0,
        "_resume": bool(resume),
        "_nativeResume": str(native_resume or ""),
        "_initialized": False,
        "_result": False,
        "_remoteError": "",
        "_step": step,
    }
    if context_turns is not None:
        fields["_contextTurns"] = list(context_turns)
    t.update(fields)
    return fields


def _apply_candidate(engine, t, entry, ident, effort):
    t["provider"] = ident["provider"]
    t["model"] = ident["model"]
    t["effort"] = effort
    try:
        adapter = providers.get(ident["provider"])
    except (ValueError, KeyError):
        adapter = None
    if getattr(adapter, "custom", False):
        t["_customAPI"] = True
    else:
        t.pop("_customAPI", None)
    if ident["provider"] == "codex":
        if ident.get("account"):
            t["codexAccount"] = ident["account"]
        if "codexAccess" in entry:
            t["codexAccess"] = entry["codexAccess"]
        if "codexFast" in entry:
            t["codexFast"] = bool(entry["codexFast"])
    # botID/botName and the other M1 identity fields stay untouched.
    if entry.get("profile"):
        t["_fallbackProfile"] = entry["profile"]
    else:
        t.pop("_fallbackProfile", None)
    if t.get("_interactive") and not getattr(adapter, "steering", False):
        t["_interactive"] = False
    return adapter


def _skip_entry(ident, diag):
    return {
        **_short(ident),
        "reason": diag["reason"],
        "code": diag["code"],
        "missing": list(diag["missing"]),
    }


def on_failure(engine, t, status, *, local=False, stage=None, internal=None):
    """Called when an attempt fails before normal error handling.

    Returns True when the turn was switched or paused (the engine must not run
    its ordinary error branch); False keeps the original behaviour.
    """
    policy = t.get("modelFallback")
    if not isinstance(policy, dict) or not isinstance(policy.get("order"), list):
        return False
    if not policy["order"]:
        return False

    existing_state = t.get("fallback")
    if isinstance(existing_state, dict):
        # Guard against duplicate failure notifications on an already-prepared
        # switch or an already-paused turn so we never double-switch or skip a backup.
        if existing_state.get("paused") and t.get("phase") == "error":
            return True
        pending_history = existing_state.get("history") or []
        if (
            pending_history
            and pending_history[-1].get("outcome") == "pending"
            and t.get("_step") == "upload"
            and not t.get("_attempted")
            and _key(_current(t)) == _key(pending_history[-1].get("to") or {})
        ):
            return True

    stage = Path(stage) if stage is not None else engine.stage(t)
    carried = carry(engine, t, stage)
    why = status if status not in ("ok", "") else "invalid_response"
    trigger = classify(why, t, carried)
    if trigger is None or trigger not in policy.get("triggers", TRIGGERS):
        return False

    state = _state(t)
    history = state["history"]
    if history and history[-1].get("outcome") == "pending":
        history[-1]["outcome"] = "failed"
        history[-1]["ended"] = time.time()
        history[-1]["detail"] = _detail(why, t)
        state["actual"] = None

    tried = {_key(ident) for ident in state["tried"]}
    seen_candidates = set()
    skipped = []
    chosen = None
    for entry in policy["order"]:
        ident = _entry_identity(entry, t)
        key = _key(ident)
        if key in seen_candidates:
            continue
        seen_candidates.add(key)
        if key in tried:
            skipped.append(
                {
                    **_short(ident),
                    "reason": "本次任务已经尝试过",
                    "code": "already_tried",
                    "missing": ["untried"],
                }
            )
            continue
        diag = diagnose_candidate(engine, t, entry, carried["need"])
        if diag["compatible"]:
            chosen = (entry, ident, diag["effort"], diag["degraded"])
            break
        skipped.append(_skip_entry(ident, diag))
    state["skipped"] = skipped

    if chosen is not None:
        _switch(engine, t, state, carried, chosen, trigger, why, stage, internal=internal)
        return True
    _pause(engine, t, state, carried, trigger, why, stage)
    return True


def _switch(
    engine, t, state, carried, chosen, trigger, why, stage, *, retry=False, internal=None
):
    if len(chosen) == 4:
        entry, ident, effort, degraded = chosen
    else:
        entry, ident, effort = chosen
        degraded = []
    previous = _current(t)
    prev_session = {
        "initialized": bool(t.get("_initialized")),
        "native": str(t.get("native") or ""),
        "resume": bool(t.get("_resume")),
        "native_resume": str(t.get("_nativeResume") or ""),
        "context_turns": list(t.get("_contextTurns") or []),
    }
    detail = _detail(why, t)
    frames.finish_blocks(t, False)
    resumed = _adopt_partial(stage, carried)
    adapter = _apply_candidate(engine, t, entry, ident, effort)
    plan = _plan_continuation(
        engine, t, previous, entry, ident, adapter, prev_session, internal=internal
    )
    cost_source = _cost_source(entry, adapter, ident)

    history = state["history"]
    last = history[-1] if history else None
    same_last = bool(
        last
        and _key(ident) == _key(last.get("to") or {})
        and last.get("outcome") != "completed"
    )
    if retry and same_last:
        retries = int(last.get("retries", 0)) + 1
        attempt_index = int(last.get("index", len(history)))
    else:
        retries = 1 if (retry and _key(previous) == _key(ident)) else 0
        attempt_index = len(history) + 1

    is_retry = bool(retry or plan["platformAction"] == "failure_retry")
    handover_payload = _build_handover(
        t,
        previous,
        ident,
        effort,
        trigger,
        detail,
        carried,
        plan,
        cost_source,
        resumed,
        attempt_index,
        retries,
        degraded,
        is_retry,
    )
    t.pop("_fallbackNote", None)
    t["_fallbackHandover"] = handover_payload
    handover_meta = handover_payload["handover"]

    record_fields = {
        "from": _short(previous),
        "to": dict(_short(ident), effort=effort),
        "reason": trigger,
        "reasonLabel": TRIGGER_LABELS[trigger],
        "detail": detail,
        "transition": plan["transition"],
        "transitionLabel": plan["transitionLabel"],
        "platformAction": plan["platformAction"],
        "origin": plan["origin"],
        "samePlatform": plan["samePlatform"],
        "resumeNativeSession": plan["resumeNativeSession"],
        "needsHistoryReplay": plan["needsHistoryReplay"],
        "handoverId": handover_meta["handoverId"],
        "degraded": [dict(row) for row in (degraded or [])],
        "context": carried["record"],
        "resumed": bool(resumed),
        "costSource": cost_source,
        "completedBy": _label(ident),
        "started": time.time(),
        "ended": None,
        "outcome": "pending",
        "skipped": list(state.get("skipped") or []),
        "retries": retries,
    }

    if retry and same_last:
        # Retrying the model that just stopped: keep one record with a retry count.
        last.update(record_fields)
    else:
        history.append({"index": attempt_index, **record_fields})
        if _key(ident) not in {_key(row) for row in state["tried"]}:
            state["tried"].append(_short(ident))
    state["paused"] = None
    state["exhausted"] = False
    state["actual"] = None
    state["completedBy"] = ""
    t["fallback"] = state
    fields = _reset_attempt(
        engine,
        t,
        resume=plan["resumeNativeSession"],
        native_resume=plan["nativeResume"],
        context_turns=plan["contextTurns"],
    )
    engine.update(t, "upload", error="", **fields)
    engine.publish(
        {
            "kind": "fallback",
            "jid": t["jid"],
            "sid": t["sid"],
            "action": "switch",
            "transition": plan["transition"],
            "fallback": state,
        }
    )
    return True


def _pause(engine, t, state, carried, trigger, why, stage):
    frames.finish_blocks(t, False)
    skipped = state.get("skipped") or []
    reasons = "；".join(f"{_label(item)}：{item['reason']}" for item in skipped) or "未配置备用模型"
    diagnostics = [
        {
            "provider": item.get("provider", ""),
            "model": item.get("model", ""),
            "account": item.get("account", ""),
            "code": item.get("code", ""),
            "reason": item.get("reason", ""),
            "missing": list(item.get("missing") or []),
        }
        for item in skipped
    ]
    state["paused"] = {
        "trigger": trigger,
        "reasonLabel": TRIGGER_LABELS[trigger],
        "detail": _detail(why, t),
        "skipped": skipped,
        "diagnostics": diagnostics,
        "context": carried["record"],
        "entry": "recover",
        "at": time.time(),
        "message": "没有兼容的备用模型",
    }
    state["exhausted"] = True
    t["fallback"] = state
    error = (
        f"没有兼容的备用模型（{TRIGGER_LABELS[trigger]}；{reasons}）。"
        "已保留当前进度和已有改动，可修复额度或配置后继续。"
    )
    engine.update(t, "error", error=error, ended=time.time())
    engine.publish(
        {
            "kind": "fallback",
            "jid": t["jid"],
            "sid": t["sid"],
            "action": "paused",
            "message": error,
            "fallback": state,
        }
    )
    return True


def recoverable(t):
    if t.get("phase") != "error":
        return False
    state = t.get("fallback")
    return isinstance(state, dict) and isinstance(state.get("paused"), dict)


def recover(engine, t, msg, *, internal=None):
    """Prepare a paused fallback task for the existing recover/continue entry."""
    state = t.get("fallback")
    if not recoverable(t):
        return False
    policy = t.get("modelFallback") if isinstance(t.get("modelFallback"), dict) else {}
    stage = engine.stage(t)
    carried = carry(engine, t, stage)
    paused = state.get("paused") or {}
    trigger = paused.get("trigger") or "output"
    override = {
        key: msg[key]
        for key in ("provider", "model", "effort", "account", "codexAccount", "costSource", "profile")
        if isinstance(msg.get(key), str) and msg.get(key, "").strip()
    }
    chosen = None
    skipped = list(paused.get("skipped") or [])
    if override:
        entry = _normal_entry(override)
        if not entry:
            raise ValueError("所选的继续模型无效。")
        diag = diagnose_candidate(engine, t, entry, carried["need"])
        if not diag["compatible"]:
            raise ValueError(f"所选模型不可用：{diag['reason']}")
        chosen = (entry, _entry_identity(entry, t), diag["effort"], diag["degraded"])
    else:
        tried = {_key(ident) for ident in state.get("tried", [])}
        seen_candidates = set()
        skipped = []
        for entry in policy.get("order") or []:
            ident = _entry_identity(entry, t)
            key = _key(ident)
            if key in seen_candidates:
                continue
            seen_candidates.add(key)
            if key in tried:
                skipped.append(
                    {
                        **_short(ident),
                        "reason": "本次任务已经尝试过",
                        "code": "already_tried",
                        "missing": ["untried"],
                    }
                )
                continue
            diag = diagnose_candidate(engine, t, entry, carried["need"])
            if diag["compatible"]:
                chosen = (entry, ident, diag["effort"], diag["degraded"])
                break
            skipped.append(_skip_entry(ident, diag))
    if chosen is None:
        # Continue entry with no untried model: retry the preferred/current one.
        entry = {
            "provider": str(t.get("provider") or ""),
            "model": str(t.get("model") or ""),
            "effort": str(t.get("effort") or ""),
        }
        if t.get("codexAccount"):
            entry["account"] = str(t["codexAccount"])
        if t.get("_fallbackProfile"):
            entry["profile"] = str(t["_fallbackProfile"])
        diag = diagnose_candidate(engine, t, entry, carried["need"])
        if not diag["compatible"]:
            raise ValueError(f"没有兼容的模型可以继续：{diag['reason']}")
        chosen = (entry, _entry_identity(entry, t), diag["effort"], diag["degraded"])
    state["paused"] = None
    state["exhausted"] = False
    state["skipped"] = skipped
    _switch(
        engine, t, state, carried, chosen, trigger, "recover", stage, retry=True, internal=internal
    )
    # The command handler now queues the task; keep the upload step.
    t["_step"] = "upload"
    t["phase"] = "queued"
    return True


def completed(engine, t):
    """Record the actual finisher once a turn completes (after any switch)."""
    state = t.get("fallback")
    if not isinstance(state, dict):
        return
    t.pop("_fallbackNote", None)
    t.pop("_fallbackHandover", None)
    t.pop("_fallbackContext", None)
    history = state.get("history") or []
    last = history[-1] if history else None
    if last and last.get("outcome") == "pending":
        last["outcome"] = "completed"
        last["ended"] = time.time()
        last["completedBy"] = _label(_current(t))
    actual = _current(t)
    state["actual"] = {
        "provider": actual["provider"],
        "model": actual["model"],
        "account": actual["account"],
        "effort": actual.get("effort", ""),
        "completedBy": _label(actual),
        "costSource": (last or {}).get("costSource", ""),
        "reason": (last or {}).get("reason", ""),
        "reasonLabel": (last or {}).get("reasonLabel", ""),
        "transition": (last or {}).get("transition", ""),
        "transitionLabel": (last or {}).get("transitionLabel", ""),
        "context": (last or {}).get("context"),
        "botID": actual["botID"],
        "botName": actual["botName"],
    }
    state["completedBy"] = state["actual"]["completedBy"]
    state["paused"] = None
    state["exhausted"] = False
    t["fallback"] = state
    engine.publish(
        {
            "kind": "fallback",
            "jid": t["jid"],
            "sid": t["sid"],
            "action": "completed",
            "fallback": state,
        }
    )
