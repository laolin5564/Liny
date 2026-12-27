"""Provider contracts shared by the engine, detached workers and desktop catalog.

Register adapters in provider_plugins.install(). Discovery never executes code
from the workspace. The parent process and a detached worker import the same
declarations independently, including in the frozen build.
"""

from __future__ import annotations

import re
from collections.abc import Callable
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
