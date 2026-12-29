"""Per-invocation stdio MCP configuration selected by each CLI adapter.

内部调度工具箱只通过各 CLI 自己的发现通道交付：Codex 读 ``-c mcp_servers.liny=…``
覆盖参数，Antigravity / Gemini 读一次性副本里的 ``.agents/mcp_config.json``，Grok 读
``.grok/config.toml``。是否交付由执行请求的 capabilities 决定，与外部 MCP 服务、桌面
和浏览器开关无关；临时 socket 与启动命令只出现在配置里，不得进入用户正文。
"""

from __future__ import annotations

import json
import os
from collections.abc import Callable, Mapping
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path

import provider_registry as providers

SERVER = "liny"
BRIDGE = "control-bridge"
NO_TEXT = ""

_AGENT = "agent"
_LIMITED = "limited"

_ON = frozenset({True, 1, "1", "true", "yes", "on", "enabled", "supported", "开", "支持", "是"})
_OFF = frozenset(
    {False, 0, "0", "false", "no", "off", "disabled", "none", "unsupported", "关", "不支持", "否"}
)

_DETAIL = {
    "argv": "内部调度工具通过命令行配置发现；外部服务与桌面、浏览器开关不影响该注入。",
    "project": "内部调度工具写入一次性副本的项目配置，退出即删除，不改动项目已有配置。",
}


class InjectionError(ValueError):
    """工具注入失败。reason 是稳定的机器可读原因，detail 可写入运行记录。"""

    def __init__(self, reason: str, detail: str):
        super().__init__(detail)
        self.reason = reason
        self.detail = detail


@dataclass(frozen=True, slots=True, kw_only=True)
class MCPProfile:
    """Configure CLI arguments in-place or return a private project config.

    ``discovery`` 是 CLI 发现 MCP 服务的方式：``argv`` 或 ``project``。
    ``narrow`` 把工具级白名单裁剪成该 CLI 的授权参数；缺省表示只能整体开关。
    ``asks_always`` 表示各种模式调用 MCP 工具都要确认，后台运行时必须预先授权。
    """

    configure: Callable
    discovery: str = "argv"
    project: tuple[str, str] | None = None
    required_pair: tuple[str, str] | None = None
    permissions: tuple[str, ...] = ()
    narrow: Callable[[tuple[str, ...]], tuple[str, ...]] | None = None
    asks_always: bool = False


@dataclass(frozen=True, slots=True)
class Limits:
    """执行请求 capabilities 中与本模块有关的裁剪结果。缺省按全部可用处理。"""

    internal_tools: bool = True
    cli_mcp: bool = True
    discovery: str = "auto"
    permissions: bool = True
    allowed_tools: tuple[str, ...] | None = None
    desktop: bool = True
    browser: bool = True
    socket: str | None = None


@dataclass(frozen=True, slots=True)
class Injection:
    """一次注入决策与结果。``public()`` 可直接写入回执，不含私有传输信息。"""

    provider: str
    channel: str = "cli-mcp"
    discovery: str = "none"
    status: str = "injected"
    reason: str = "injected"
    detail: str = ""
    path: str | None = None
    external: tuple[str, ...] = ()
    private: tuple[str, ...] = ()

    def public(self) -> dict:
        return {
            "provider": self.provider,
            "channel": self.channel,
            "discovery": self.discovery,
            "status": self.status,
            "reason": self.reason,
            "detail": self.detail,
            "path": self.path,
            "external": list(self.external),
        }


def _profile(provider) -> MCPProfile:
    adapter = providers.get(provider)
    if providers.supports_mcp(provider, "agent") and adapter.cli:
        profile = adapter.cli().injection
        if profile:
            return profile
    raise ValueError("此智能体不支持命令行 MCP 注入。")


def _raw(capabilities, *keys):
    if capabilities is None:
        return None
    for key in keys:
        if isinstance(capabilities, Mapping):
            if key in capabilities:
                return capabilities[key]
        elif hasattr(capabilities, key):
            value = getattr(capabilities, key)
            if value is not None:
                return value
    return None


def _flag(value, default: bool = True) -> bool:
    if value is None:
        return default
    if isinstance(value, Mapping):
        for key in ("enabled", "supported", "available", "ok"):
            if key in value:
                return _flag(value[key], default)
        return default
    if isinstance(value, str):
        text = value.strip().lower()
        if text in _ON:
            return True
        if text in _OFF:
            return False
        return default
    return bool(value)


def _switch(value, default: bool = True) -> bool:
    """白名单序列只表达裁剪范围，不改变开关本身。"""
    if isinstance(value, (list, tuple, set, frozenset)):
        return default
    return _flag(value, default)


def _names(value) -> tuple[str, ...] | None:
    if value is None or isinstance(value, (bool, Mapping)):
        return None
    if isinstance(value, str):
        parts = [part.strip() for part in value.replace(" ", ",").split(",")]
    elif isinstance(value, (list, tuple, set, frozenset)):
        parts = [str(part).strip() for part in value]
    else:
        return None
    return tuple(dict.fromkeys(part for part in parts if part))


def limits(capabilities=None) -> Limits:
    """把请求里的 capabilities 读成本模块的开关，缺省按全部可用处理。"""
    mcp = _raw(capabilities, "mcp", "cli_mcp", "mcp_cli", "external_mcp", "tools")
    discovery = _raw(
        capabilities, "discovery", "mcp_discovery", "mcpDiscovery", "tool_discovery"
    )
    if isinstance(mcp, Mapping):
        if discovery is None:
            discovery = mcp.get("discovery", mcp.get("method"))
    allowed = _names(
        _raw(
            capabilities,
            "allowed_tools",
            "allowedTools",
            "mcp_tools",
            "tools",
            "tool_names",
        )
    )
    permission = _raw(capabilities, "permissions", "cli_permissions", "permission")
    if isinstance(permission, Mapping) and allowed is None:
        allowed = _names(
            permission.get("allowed_tools", permission.get("tools", permission.get("allow")))
        )
    socket = _raw(capabilities, "socket", "socket_path", "mcp_socket")
    method = discovery.strip().lower() if isinstance(discovery, str) else ""
    return Limits(
        internal_tools=_switch(
            _raw(
                capabilities,
                "internal_tools",
                "internalTools",
                "internal",
                "scheduling",
                "orchestration_tools",
                "task_tools",
            )
        ),
        cli_mcp=_switch(mcp),
        discovery=method or "auto",
        permissions=_flag(permission),
        allowed_tools=allowed,
        desktop=_flag(_raw(capabilities, "desktop", "desktop_tools")),
        browser=_flag(_raw(capabilities, "browser", "browser_tools")),
        socket=socket if isinstance(socket, str) and socket else None,
    )


def private_tokens(command=None, args=(), socket=None) -> tuple[str, ...]:
    """临时 socket 与启动命令：只允许出现在配置里，不得进入用户正文。"""
    tokens = [str(command)] if command else []
    tokens.extend(str(arg) for arg in args or ())
    if socket:
        tokens.append(str(socket))
    return tuple(dict.fromkeys(token for token in tokens if token))


def contains_private(text, *items) -> bool:
    """判断一段文字是否泄露了私有传输信息（socket 路径、启动命令）。"""
    body = str(text)
    for item in items:
        if isinstance(item, Injection):
            tokens = item.private
        elif isinstance(item, (list, tuple, set, frozenset)):
            tokens = tuple(item)
        else:
            tokens = (item,)
        if any(token and str(token) in body for token in tokens):
            return True
    return False


def prompt_text(_injection=None) -> str:
    """MCP 注入不向用户正文追加任何内容；正文只来自 user 字段。"""
    return NO_TEXT


def external_services(root, provider=None) -> tuple[str, ...]:
    """桌面设置里的外部服务名称，仅作诊断；内部注入不以它为前提。"""
    if root is None:
        return ()
    try:
        import mcp_hub

        servers = mcp_hub.services(root, provider)
    except (ImportError, OSError, ValueError, TypeError, KeyError, AttributeError):
        return ()
    names = []
    for server in servers if isinstance(servers, (list, tuple)) else ():
        if isinstance(server, Mapping):
            name = server.get("name") or server.get("id")
            if isinstance(name, str) and name:
                names.append(name)
    return tuple(dict.fromkeys(names))


def plan(provider, capability=None, *, mode=_AGENT, root=None, external=None) -> Injection:
    """按 capabilities 决定发现方式，并给出具体的注入或降级原因。"""
    limits_ = limits(capability)
    names = tuple(external) if external is not None else external_services(root, provider)
    if not limits_.internal_tools:
        return Injection(
            provider,
            "none",
            "none",
            "skipped",
            "internal-tools-off",
            "能力声明关闭了内部调度工具，本轮不注入命令行工具。",
            external=names,
        )
    try:
        profile = _profile(provider)
    except ValueError:
        return Injection(
            provider,
            BRIDGE,
            "none",
            "degraded",
            "provider-unsupported",
            "该智能体不支持命令行 MCP 注入，内部调度改走控制桥。",
            external=names,
        )
    path = "/".join(profile.project) if profile.project else None
    if not limits_.cli_mcp:
        return Injection(
            provider,
            BRIDGE,
            profile.discovery,
            "degraded",
            "cli-mcp-off",
            "能力声明里命令行工具发现不可用，内部调度改走控制桥。",
            path=path,
            external=names,
        )
    if limits_.discovery not in ("auto", profile.discovery):
        return Injection(
            provider,
            BRIDGE,
            profile.discovery,
            "degraded",
            "discovery-unsupported",
            f"{provider} 只能通过 {profile.discovery} 发现工具，无法按 {limits_.discovery} 注入；"
            "内部调度改走控制桥。",
            path=path,
            external=names,
        )
    if mode != _AGENT and profile.required_pair:
        return Injection(
            provider,
            BRIDGE,
            profile.discovery,
            "skipped",
            "mode-without-tools",
            "当前模式不启用命令行工具，未注入内部工具；内部调度改走控制桥。",
            path=path,
            external=names,
        )
    return Injection(
        provider,
        "cli-mcp",
        profile.discovery,
        "injected",
        "injected",
        _DETAIL[profile.discovery],
        path=path,
        external=names,
        private=private_tokens(socket=limits_.socket),
    )


def _note(receipt, injection: Injection) -> None:
    if receipt is not None:
        receipt.append(injection)


def _mode(profile: MCPProfile, argv) -> str:
    if profile.required_pair and profile.required_pair not in zip(argv, argv[1:]):
        return _LIMITED
    return _AGENT


def inject(
    provider,
    argv,
    command,
    args,
    folder,
    capability=None,
    *,
    receipt=None,
    root=None,
    external=None,
) -> list[str]:
    """Return a fresh argv. For project-scoped CLIs, stage config for project().

    ``capability`` 是执行请求里的 capabilities；缺省时保持旧行为，按可用注入。
    传入 ``receipt`` 列表时追加一条 Injection 记录，调用方据此读取降级原因。
    ``root`` 仅用于统计并存的桌面外部服务名称（诊断），不参与是否注入的判断。
    """
    result = list(argv)
    profile = _profile(provider)
    limits_ = limits(capability)
    mode = _mode(profile, result)
    names = tuple(external) if external is not None else external_services(root, provider)
    if (
        not limits_.internal_tools
        or not limits_.cli_mcp
        or limits_.discovery not in ("auto", profile.discovery)
        or (mode != _AGENT and not (isinstance(capability, dict) and capability.get("internal_session")))
    ):
        _note(receipt, plan(provider, capability, mode=mode, external=names))
        return result
    try:
        command = os.fspath(command)
    except TypeError as error:
        raise InjectionError("invalid-command", "MCP 服务参数无效。") from error
    if (
        not isinstance(command, str)
        or not os.path.isabs(command)
        or not isinstance(args, (tuple, list))
        or not all(isinstance(arg, str) and "\x00" not in arg for arg in [command, *args])
    ):
        raise InjectionError("invalid-command", "MCP 服务参数无效。")
    try:
        data = profile.configure(result, command, args)
    except (TypeError, ValueError) as error:
        raise InjectionError("config-invalid", "无法生成工具配置。") from error
    names = tuple(external) if external is not None else external_services(root, provider)
    private = private_tokens(command, args, limits_.socket)
    if not profile.project:
        _note(
            receipt,
            Injection(
                provider,
                "cli-mcp",
                profile.discovery,
                "injected",
                "injected",
                _DETAIL[profile.discovery],
                external=names,
                private=private,
            ),
        )
        return result
    path = "/".join(profile.project)
    private_config = Path(folder) / profile.project[1]
    try:
        with private_config.open("x", encoding="utf-8") as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(data)
    except FileExistsError:
        _note(
            receipt,
            Injection(
                provider,
                BRIDGE,
                profile.discovery,
                "degraded",
                "staging-exists",
                "一次性副本里已有工具配置，未覆盖；内部调度改走控制桥。",
                path=path,
                external=names,
                private=private,
            ),
        )
        return result
    except OSError as error:
        raise InjectionError("staging-failed", "无法写入一次性工具配置，内部调度改走控制桥。") from error
    _note(
        receipt,
        Injection(
            provider,
            "cli-mcp",
            profile.discovery,
            "injected",
            "injected",
            _DETAIL[profile.discovery],
            path=path,
            external=names,
            private=private,
        ),
    )
    return result


def permissions(provider, capability=None) -> list[str]:
    """该 CLI 需要的授权参数；按 capabilities 裁剪到指定工具或整体收回。"""
    profile = _profile(provider)
    limits_ = limits(capability)
    if not profile.permissions or not limits_.internal_tools or not limits_.cli_mcp:
        return []
    if not limits_.permissions:
        return []
    if limits_.allowed_tools is None:
        return list(profile.permissions)
    if profile.narrow is None:
        return list(profile.permissions)
    return list(profile.narrow(limits_.allowed_tools))


def _toml(value):
    # TOML basic strings and JSON strings have the same escapes for argv.
    # Keep astral characters as UTF-8 instead of JSON surrogate pairs.
    return json.dumps(value, ensure_ascii=False).replace("\x7f", "\\u007f")


def _codex(argv, command, args):
    # Access policy is supplied independently at thread/start and thread/resume.
    at = argv.index("app-server") + 1
    settings = (
        "mcp_servers.liny={command="
        + _toml(command)
        + ",args="
        + _toml(args)
        + ",enabled=true,startup_timeout_sec=15}"
    )
    argv[at:at] = ["-c", settings]
    return argv


def _agy(_argv, command, args):
    return json.dumps(
        {"mcpServers": {"liny": {"command": command, "args": args}}},
        ensure_ascii=False,
    )


def _grok(_argv, command, args):
    return (
        "[mcp_servers.liny]\n"
        f"command = {_toml(command)}\nargs = {_toml(args)}\nenabled = true\n"
    )


def _agy_narrow(names: tuple[str, ...]) -> tuple[str, ...]:
    if not names:
        return ()
    allow = [f"mcp(liny/{name})" for name in names]
    settings = json.dumps(
        {"permissions": {"allow": allow}}, ensure_ascii=False, separators=(",", ":")
    )
    return ("--settings", settings)


def _grok_narrow(names: tuple[str, ...]) -> tuple[str, ...]:
    if not names:
        return ()
    return tuple(arg for name in names for arg in ("--allow", f"MCPTool(liny__{name})"))


CODEX = MCPProfile(configure=_codex, discovery="argv")
AGY = MCPProfile(
    configure=_agy,
    discovery="project",
    project=(".agents", "mcp_config.json"),
    required_pair=("--mode", "auto"),
    permissions=("--settings", '{"permissions":{"allow":["mcp(liny/*)"]}}'),
    narrow=_agy_narrow,
)
GROK = MCPProfile(
    configure=_grok,
    discovery="project",
    project=(".grok", "config.toml"),
    required_pair=("--permission-mode", "auto"),
    permissions=("--allow", "MCPTool(liny__*)"),
    narrow=_grok_narrow,
    asks_always=True,
)


@contextmanager
def project(
    provider, workspace, folder, capability=None, *, receipt=None, root=None, external=None
):
    """Expose staged config inside the disposable copy only during CLI execution.

    Never overwrite a project's own config or follow links in the snapshot.
    An existing profile leaves the provider's own tools available.
    """
    limits_ = limits(capability)
    profile = _profile(provider)
    if not profile.project:
        yield True
        return
    parent, name = profile.project
    path = "/".join(profile.project)
    names = tuple(external) if external is not None else external_services(root, provider)
    if (
        not limits_.internal_tools
        or not limits_.cli_mcp
        or limits_.discovery not in ("auto", profile.discovery)
    ):
        _note(receipt, plan(provider, capability, external=names))
        yield False
        return
    try:
        data = (Path(folder) / name).read_bytes()
    except FileNotFoundError:
        _note(
            receipt,
            Injection(
                provider,
                BRIDGE,
                profile.discovery,
                "degraded",
                "staging-missing",
                "一次性工具配置缺失，命令行里没有内部工具；内部调度改走控制桥。",
                path=path,
                external=names,
            ),
        )
        yield False
        return
    target = Path(workspace) / parent
    created = False
    try:
        try:
            target.mkdir(mode=0o700)
            created = True
        except FileExistsError:
            if target.is_symlink() or not target.is_dir():
                _note(
                    receipt,
                    Injection(
                        provider,
                        BRIDGE,
                        profile.discovery,
                        "degraded",
                        "config-occupied",
                        "项目配置位置不是普通目录，保留原状；内部调度改走控制桥。",
                        path=path,
                        external=names,
                    ),
                )
                yield False
                return
    except OSError as error:
        raise InjectionError("config-unwritable", "无法创建项目配置目录。") from error
    try:
        directory = os.open(target, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError as error:
        raise InjectionError("config-unwritable", "无法打开项目配置目录。") from error
    try:
        try:
            fd = os.open(
                name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
                dir_fd=directory,
            )
        except FileExistsError:
            _note(
                receipt,
                Injection(
                    provider,
                    BRIDGE,
                    profile.discovery,
                    "degraded",
                    "config-preserved",
                    "项目已有自己的工具配置，保留原样；内部调度改走控制桥。",
                    path=path,
                    external=names,
                ),
            )
            yield False
            return
        except PermissionError as error:
            raise InjectionError("config-unwritable", "无法创建项目工具配置。") from error
        with os.fdopen(fd, "wb") as file:
            try:
                file.write(data)
                file.flush()
                _note(
                    receipt,
                    Injection(
                        provider,
                        "cli-mcp",
                        profile.discovery,
                        "injected",
                        "injected",
                        "一次性副本中的内部工具配置已生效，退出后删除。",
                        path=path,
                        external=names,
                    ),
                )
                yield True
            finally:
                with suppress(OSError):
                    os.unlink(name, dir_fd=directory)
    finally:
        with suppress(OSError):
            if created:
                if os.path.samestat(os.fstat(directory), target.lstat()):
                    target.rmdir()
        os.close(directory)
