"""Provider contracts shared by the engine, detached workers and desktop catalog.

Register adapters in provider_plugins.install(). Discovery never executes code
from the workspace. The parent process and a detached worker import the same
declarations independently, including in the frozen build.
"""

from __future__ import annotations

import re
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import TYPE_CHECKING

import provider_plugins

if TYPE_CHECKING:
    from mcp_inject import MCPProfile

DEFAULT_CONTEXT = 65_536
MODES = ("ask", "edit", "agent")
EFFORTS = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")


@dataclass(frozen=True, slots=True, kw_only=True)
class CLIAdapter:
    """Hooks for the shared CLI process lifecycle. rpc owns its bidirectional IO."""

    account: Callable
    command: Callable
    models: Callable | None = None
    prepare: Callable | None = None
    rpc: Callable | None = None
    injection: MCPProfile | None = None
    combined_version: bool = False
    default_first: bool = False
    verify_images: bool = False
    reply_env: str = ""  # Raises the CLI's cap on tool results, in bytes.


CAPABILITIES_VERSION = 1
# Versioned capability vocabulary. Every field is independent so callers can
# choose native interaction, internal tools or a structured task channel
# separately instead of inferring them from one "tools" boolean.
CAPABILITY_FIELDS = {
    "instructions": ("developer", "system", "inline", "none"),
    "ask": ("native", "queue", "none"),
    "internal_tools": ("native", "mcp", "none"),
    "task_channel": ("structured", "text", "none"),
    "attachments": ("images", "files", "all", "none"),
    "resume": (True, False),
    "steering": (True, False),
}


def _capability_gap(name: str, value) -> str:
    """Human-readable limitation for a fallback capability value."""
    if name == "instructions" and value == "none":
        return "未声明独立指令通道，运行指令只能内联在正文中。"
    if name == "ask":
        if value == "queue":
            return "未声明原生提问，使用持久化待答队列。"
        if value == "none":
            return "未声明提问能力，问答不可用。"
    if name == "internal_tools" and value == "none":
        return "未声明内部工具，内部调度动作不可用。"
    if name == "task_channel":
        if value == "text":
            return "未声明结构化任务通道，保留文本回答与手动操作入口。"
        if value == "none":
            return "未声明结构化任务通道，仅保留自然语言回答。"
    if name == "attachments" and value == "none":
        return "未声明附件能力，不能接收图片或文件。"
    if name == "resume" and not value:
        return "未声明会话恢复能力，无法续聊。"
    if name == "steering" and not value:
        return "未声明中途引导能力，无法在运行中补充要求。"
    return ""


def _legacy_capabilities(adapter) -> dict:
    """Derive a conservative declaration from the legacy boolean fields."""
    tools = bool(adapter.tools)
    mcp = bool(adapter.mcp)
    return {
        "instructions": "none",
        "ask": "queue" if tools else "none",
        "internal_tools": "mcp" if tools and mcp else ("native" if tools else "none"),
        "task_channel": "text" if tools else "none",
        "attachments": "images" if adapter.images else "none",
        "resume": bool(adapter.resume),
        "steering": bool(adapter.steering),
    }


def _legacy_degradation(legacy: dict, prefix: str) -> dict[str, str]:
    degraded = {}
    for name, value in legacy.items():
        gap = _capability_gap(name, value)
        if gap:
            degraded[name] = prefix + gap
    return degraded


def _capability_value_valid(name: str, value) -> bool:
    if name in ("resume", "steering"):
        return isinstance(value, bool)
    return isinstance(value, str) and value in CAPABILITY_FIELDS[name]


def _safe_capability_name(key) -> str:
    if isinstance(key, str) and len(key) <= 32 and key.replace("_", "a").isalnum():
        return key
    return "未知字段"


@dataclass(frozen=True, slots=True, kw_only=True)
class Capabilities:
    """Normalized capability declaration. Unknown input never raises here."""

    version: int = CAPABILITIES_VERSION
    declared: bool = False
    instructions: str = "none"
    ask: str = "none"
    internal_tools: str = "none"
    task_channel: str = "none"
    attachments: str = "none"
    resume: bool = False
    steering: bool = False
    degraded: tuple[tuple[str, str], ...] = ()

    def as_dict(self) -> dict:
        row = {
            "version": self.version,
            "declared": self.declared,
            "instructions": self.instructions,
            "ask": self.ask,
            "internal_tools": self.internal_tools,
            "task_channel": self.task_channel,
            "attachments": self.attachments,
            "resume": self.resume,
            "steering": self.steering,
            "degraded": dict(self.degraded),
        }
        return row


def normalize_capabilities(adapter, raw) -> Capabilities:
    """Accept legacy plugins, partial maps and unknown versions with reasons."""
    legacy = _legacy_capabilities(adapter)
    if isinstance(raw, Capabilities):
        return raw
    if raw is None:
        degraded = {"legacy": "旧插件未声明 capabilities，按旧布尔字段推断。"}
        degraded.update(_legacy_degradation(legacy, "旧插件未声明 capabilities："))
        return Capabilities(**legacy, declared=False, degraded=tuple(degraded.items()))
    if not isinstance(raw, Mapping):
        reason = "capabilities 不是字典，已按旧布尔字段推断。"
        degraded = {"legacy": reason}
        degraded.update(_legacy_degradation(legacy, reason))
        return Capabilities(**legacy, declared=False, degraded=tuple(degraded.items()))
    degraded: dict[str, str] = {}
    if "version" not in raw:
        version = CAPABILITIES_VERSION
        degraded["version"] = f"缺少 version，按当前能力版本 {CAPABILITIES_VERSION} 解析。"
    else:
        declared_version = raw["version"]
        if type(declared_version) is not int or declared_version != CAPABILITIES_VERSION:
            if isinstance(declared_version, int) and not isinstance(declared_version, bool):
                reason = (
                    f"能力声明版本 {declared_version} 不受支持"
                    f"（当前能力版本为 {CAPABILITIES_VERSION}），已回退旧字段推断。"
                )
            else:
                reason = (
                    f"能力声明版本无法识别（当前能力版本为 {CAPABILITIES_VERSION}），"
                    "已回退旧字段推断。"
                )
            degraded = {"version": reason}
            degraded.update(_legacy_degradation(legacy, reason))
            return Capabilities(**legacy, declared=False, degraded=tuple(degraded.items()))
        version = declared_version
    values = dict(legacy)
    for key in raw:
        if key in CAPABILITY_FIELDS or key in ("version", "declared", "degraded"):
            continue
        name = _safe_capability_name(key)
        degraded[name] = f"未知能力 {name}：能力版本 {CAPABILITIES_VERSION} 未定义，已忽略。"
    for name in CAPABILITY_FIELDS:
        if name not in raw:
            degraded[name] = f"缺少能力字段 {name}，已按旧字段推断为 {legacy[name]!r}。"
            continue
        value = raw[name]
        if not _capability_value_valid(name, value):
            degraded[name] = (
                f"能力 {name} 取值无法识别，已降级为旧字段推断值 {legacy[name]!r}。"
            )
            continue
        values[name] = value
    return Capabilities(**values, version=version, declared=True, degraded=tuple(degraded.items()))


@dataclass(frozen=True, slots=True, kw_only=True)
class Provider:
    id: str
    title: str
    short: str
    transport: str
    probe: Callable
    run: Callable | None = None
    cli: Callable[[], CLIAdapter] | None = None
    parse: Callable | None = None
    read_quota: Callable | None = None
    quota_source: str = ""
    aliases: tuple[str, ...] = ()
    modes: tuple[str, ...] = MODES
    efforts: tuple[str, ...] = ()
    images: bool = False
    tools: bool = False
    mcp: bool = False
    resume: bool = False
    steering: bool = False
    usage: bool = False
    default_off: bool = False
    custom: bool = False
    context: int = DEFAULT_CONTEXT
    model_context: tuple[tuple[str, int], ...] = ()
    capabilities: Capabilities | Mapping | None = None

    def __post_init__(self) -> None:
        raw = self.capabilities
        normalized = normalize_capabilities(self, raw)
        object.__setattr__(self, "capabilities", normalized)
        # A new plugin that only declares capabilities still satisfies the
        # legacy boolean entry points. Legacy plugins (raw None) and replace()
        # copies are untouched so existing validation rules keep working.
        if isinstance(raw, Mapping):
            if normalized.resume:
                object.__setattr__(self, "resume", True)
            if normalized.steering:
                object.__setattr__(self, "steering", True)
            if normalized.attachments in ("images", "all"):
                object.__setattr__(self, "images", True)
            if normalized.internal_tools != "none":
                object.__setattr__(self, "tools", True)
            if normalized.internal_tools == "mcp":
                object.__setattr__(self, "mcp", True)

    @property
    def local(self) -> bool:
        return self.transport != "mini"

    @property
    def quota(self) -> bool:
        return self.read_quota is not None

    def public(self) -> dict:
        """Only non-secret, JSON-native fields form the ready event."""
        return dict(
            id=self.id,
            title=self.title,
            short=self.short,
            transport=self.transport,
            images=self.images,
            modes=list(self.modes),
            efforts=list(self.efforts),
            tools=self.tools,
            mcp=self.mcp,
            resume=self.resume,
            steering=self.steering,
            usage=self.usage,
            capabilities=self.capabilities.as_dict(),
            quota=self.quota,
            defaultOff=self.default_off,
            contextChars=self.context,
            **({"custom": True} if self.custom else {}),
        )


_PROVIDERS: dict[str, Provider] = {}


def register(adapter: Provider) -> Provider:
    """Register one source-defined adapter before the engine starts."""
    # The ID is also a directory name under LocalSessions and, for shared CLIs,
    # an executable basename. Never interpret an arbitrary incoming ID as a path.
    if (
        not isinstance(adapter.id, str)
        or not re.fullmatch(r"[a-z][a-z0-9_-]*", adapter.id)
        or adapter.id in _PROVIDERS
    ):
        raise ValueError("智能体标识无效或已注册。")
    if adapter.transport not in ("mini", "cli", "api") or not callable(adapter.probe):
        raise ValueError("智能体需要有效的执行位置和连接探测方法。")
    if adapter.local != callable(adapter.run) or (
        adapter.cli is not None and (not callable(adapter.cli) or adapter.transport != "cli")
    ):
        raise ValueError("智能体的执行方法与执行位置不符。")
    if not adapter.modes or any(mode not in MODES for mode in adapter.modes):
        raise ValueError("智能体需要有效的工作模式。")
    if adapter.mcp and (not adapter.tools or "agent" not in adapter.modes):
        raise ValueError("MCP 接入需要开发模式和工具能力。")
    if adapter.quota != bool(adapter.quota_source) or (adapter.quota and not callable(adapter.read_quota)):
        raise ValueError("额度查询方法与数据来源需要一起声明。")
    budgets = [adapter.context, *(size for _, size in adapter.model_context)]
    if any(not isinstance(size, int) or isinstance(size, bool) or size <= 0 for size in budgets):
        raise ValueError("历史字符预算需要正整数。")
    _PROVIDERS[adapter.id] = adapter
    return adapter


def get(provider: str) -> Provider:
    adapter = _PROVIDERS.get(provider) if isinstance(provider, str) else None
    if adapter is None:
        raise ValueError("未知智能体，请从已连接的列表选择。")
    return adapter


def ids() -> tuple[str, ...]:
    return tuple(_PROVIDERS)


def local_ids() -> tuple[str, ...]:
    return tuple(p.id for p in _PROVIDERS.values() if p.local)


def display_name(provider: str) -> str:
    """Deleted providers can still appear in historical proposals and running teams."""
    adapter = _PROVIDERS.get(provider)
    return (adapter.aliases or (adapter.short,))[0] if adapter else provider


def names() -> dict[str, str]:
    return {key: labels[0] for key, labels in aliases().items()}


def aliases() -> dict[str, tuple[str, ...]]:
    return {p.id: p.aliases or (p.short, p.id) for p in _PROVIDERS.values()}


def quota_sources() -> dict[str, str]:
    return {p.id: p.quota_source for p in _PROVIDERS.values() if p.quota}


def catalog() -> list[dict]:
    return [p.public() for p in _PROVIDERS.values()]


def supports_mcp(provider: str, mode: str) -> bool:
    if mode != "agent" or not isinstance(provider, str):
        return False
    adapter = _PROVIDERS.get(provider)
    return bool(adapter and adapter.mcp)


def capabilities(provider: str) -> dict:
    """Return the versioned, JSON-native capability map for one provider."""
    return get(provider).capabilities.as_dict()


def supports_capability(provider: str, name: str, *, value=None) -> bool:
    """Whether a provider supports a capability, optionally a specific mode."""
    adapter = _PROVIDERS.get(provider) if isinstance(provider, str) else None
    if adapter is None or not isinstance(name, str) or name not in CAPABILITY_FIELDS:
        return False
    actual = getattr(adapter.capabilities, name)
    if value is not None:
        return actual == value
    if isinstance(actual, bool):
        return actual
    return actual != "none"


def capability_reason(provider: str, name: str, *, value=None) -> str:
    """Return an explicit degradation reason, or "" when the request holds."""
    adapter = _PROVIDERS.get(provider) if isinstance(provider, str) else None
    if adapter is None:
        return f"未知智能体 {provider!r}，无法确认 {name} 能力。"
    if not isinstance(name, str) or name not in CAPABILITY_FIELDS:
        return (
            f"未知能力 {_safe_capability_name(name)}："
            f"能力版本 {CAPABILITIES_VERSION} 未定义，已降级为不可用。"
        )
    actual = getattr(adapter.capabilities, name)
    reasons = dict(adapter.capabilities.degraded)
    reason = reasons.get(name, "")
    if value is not None:
        if actual == value:
            return ""
        return reason or f"{adapter.id} 的 {name} 为 {actual!r}，不支持 {value!r}。"
    if isinstance(actual, bool):
        supported = actual
    else:
        supported = actual != "none"
    if supported:
        return ""
    return reason or f"{adapter.id} 未声明 {name} 能力。"


def context_chars(provider: str, model: str = "") -> int:
    """Liny history budget in Unicode characters, independent of token limits."""
    try:
        adapter = get(provider)
    except ValueError:
        return DEFAULT_CONTEXT
    if model and isinstance(model, str):
        for pattern, budget in adapter.model_context:
            if pattern == model or (pattern.startswith("*") and model.endswith(pattern[1:])):
                return budget
    return adapter.context


def reply_chars(provider: str, model: str = "") -> int:
    """Length of one get_context reply that a CLI should pass on whole.

    The history travels as a tool result, and CLIs cut or withhold long results.
    Allow the history budget and half as much again for the other material.
    """
    return context_chars(provider, model) * 3 // 2


def prepare_custom(profiles: list[dict]) -> dict[str, dict]:
    """Validate a complete replacement before changing the live registry."""
    import custom_api

    if not isinstance(profiles, list):
        raise ValueError("无法读取模型服务列表。")
    result = {}
    for row in profiles:
        cfg = custom_api.validate(row)
        pid = cfg["id"]
        if pid in result or (pid in _PROVIDERS and not _PROVIDERS[pid].custom):
            raise ValueError("提供商标识与现有智能体重复。")
        result[pid] = cfg
    return result


def install_custom(profiles: dict[str, dict]) -> None:
    """One registry per engine process. Never capture a key, URL or user callback."""
    global _PROVIDERS
    import custom_api

    entries = {k: v for k, v in _PROVIDERS.items() if not v.custom}
    for pid, cfg in profiles.items():
        tools = cfg.get("tools", True)
        entries[pid] = Provider(
            id=pid, title=cfg["title"], short=cfg["title"], aliases=(cfg["title"], pid),
            transport="api", custom=True, probe=_custom_probe, run=custom_api.run,
            images=True, tools=tools, mcp=tools, resume=True, steering=True, usage=True,
            modes=MODES if tools else ("ask",),
            capabilities={
                "version": CAPABILITIES_VERSION,
                "instructions": "system",
                "ask": "queue" if tools else "none",
                "internal_tools": "native" if tools else "none",
                "task_channel": "structured" if tools else "text",
                "attachments": "images",
                "resume": True,
                "steering": True,
            },
        )
    _PROVIDERS = entries


def _custom_probe(_provider, *, profile):
    import custom_api

    return custom_api.probe(profile)


def is_custom(provider: str) -> bool:
    adapter = _PROVIDERS.get(provider) if isinstance(provider, str) else None
    return bool(adapter and adapter.custom)


def _connection(adapter: Provider, transport, key, profile=None) -> dict:
    # No adapter can read the settings for a different provider.
    if adapter.custom:
        if not isinstance(profile, dict) or profile.get("id") != adapter.id:
            raise ValueError("找不到对应的模型服务配置。")
        return {"profile": profile}
    if not adapter.local:
        return {"transport": transport}
    if adapter.id == "deepseek":
        return {"key": key}
    return {}


def probe(provider: str, *, transport=None, key="", profile=None) -> dict:
    adapter = get(provider)
    info = adapter.probe(provider, **_connection(adapter, transport, key, profile))
    # Claude's device protocol permits multiple aliases for the same model.
    if not adapter.local or adapter.custom or not isinstance(info, dict):
        return info
    if not isinstance(info.get("models"), list):
        return info
    # A signed-in CLI can have a temporarily empty directory. Preserve its
    # availability and auth verdict independently of model-specific metadata.
    rows = {}
    for row in info["models"]:
        mid = row.get("id") if isinstance(row, dict) else None
        if not isinstance(mid, str) or not mid or mid in rows:
            continue
        offered = row.get("efforts")
        levels = []
        if isinstance(offered, (list, tuple)):
            for level in offered:
                if level in adapter.efforts and level not in levels:
                    levels.append(level)
        rows[mid] = dict(row, efforts=levels)
    result = dict(info, models=list(rows.values()))
    default = result.get("defaultModel", "")
    if not isinstance(default, str) or (default and default not in rows):
        result["defaultModel"] = ""
    return result


def read_quota(provider: str, *, transport=None, key="") -> dict:
    adapter = get(provider)
    if not adapter.read_quota:
        raise ValueError("这个智能体没有可查询的额度。")
    return adapter.read_quota(**_connection(adapter, transport, key))


def run_local(workspace, stage, message, options, emit, cancelled, *, key="", profile=None) -> None:
    from provider_stream import PublicError

    adapter = get(options.get("provider"))
    if not adapter.local or not adapter.run:
        raise PublicError("请通过 Claude Code 的订阅连接运行。")
    if cancelled():
        return
    if options.get("mode", "edit") not in adapter.modes:
        raise PublicError("当前智能体不支持此工作模式。")
    if options.get("effort") and options["effort"] not in adapter.efforts:
        raise PublicError("当前智能体不支持此思考强度。")
    if not adapter.resume and (options.get("resume") or options.get("native")):
        raise PublicError("当前智能体不支持原生续聊。")
    if not adapter.images and any(
        part.get("type") == "image" for part in message.get("message", {}).get("content", [])
    ):
        raise PublicError(f"{adapter.title} 不支持图片，请移除图片或切换智能体。")
    adapter.run(
        workspace, stage, message, options, emit, cancelled,
        **_connection(adapter, None, key, profile),
    )


provider_plugins.install()
