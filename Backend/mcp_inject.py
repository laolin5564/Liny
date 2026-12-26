"""Per-invocation stdio MCP configuration selected by each CLI adapter."""

from __future__ import annotations

import json
import os
from collections.abc import Callable
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path

import provider_registry as providers


@dataclass(frozen=True, slots=True, kw_only=True)
class MCPProfile:
    """Configure CLI arguments in-place or return a private project config."""

    configure: Callable
    project: tuple[str, str] | None = None
    required_pair: tuple[str, str] | None = None
    permissions: tuple[str, ...] = ()


def _profile(provider) -> MCPProfile:
    adapter = providers.get(provider)
    if providers.supports_mcp(provider, "agent") and adapter.cli:
        profile = adapter.cli().injection
        if profile:
            return profile
    raise ValueError("此智能体不支持命令行 MCP 注入。")


def permissions(provider) -> list[str]:
    return list(_profile(provider).permissions)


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


CODEX = MCPProfile(configure=_codex)
AGY = MCPProfile(
    configure=_agy,
    project=(".agents", "mcp_config.json"),
    required_pair=("--mode", "auto"),
    permissions=("--settings", '{"permissions":{"allow":["mcp(liny/*)"]}}'),
)
GROK = MCPProfile(
    configure=_grok,
    project=(".grok", "config.toml"),
    required_pair=("--permission-mode", "auto"),
    permissions=("--allow", "mcp__liny__*"),
)


def inject(provider, argv, command, args, folder) -> list[str]:
    """Return a fresh argv. For project-scoped CLIs, stage config for project()."""
    result = list(argv)
    profile = _profile(provider)
    if profile.required_pair and profile.required_pair not in zip(result, result[1:]):
        return result
    command = os.fspath(command)
    if not isinstance(command, str) or not os.path.isabs(command):
        raise ValueError("MCP 服务需要绝对路径。")
    if not isinstance(args, (tuple, list)) or not all(
        isinstance(arg, str) and "\x00" not in arg for arg in [command, *args]
    ):
        raise ValueError("MCP 服务参数无效。")
    data = profile.configure(result, command, args)
    if not profile.project:
        return result
    private = Path(folder) / profile.project[1]
    with private.open("x", encoding="utf-8") as file:
        os.fchmod(file.fileno(), 0o600)
        file.write(data)
    return result


@contextmanager
def project(provider, workspace, folder):
    """Expose staged config inside the disposable copy only during CLI execution.

    Never overwrite a project's own config or follow links in the snapshot.
    An existing profile leaves the provider's own tools available.
    """
    profile = _profile(provider)
    if not profile.project:
        yield True
        return
    parent, name = profile.project
    try:
        data = (Path(folder) / name).read_bytes()
    except FileNotFoundError:
        yield False
        return
    path = Path(workspace) / parent
    created = False
    try:
        path.mkdir(mode=0o700)
        created = True
    except FileExistsError:
        if path.is_symlink() or not path.is_dir():
            yield False
            return
    except PermissionError:
        yield False
        return
    try:
        directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except PermissionError:
        yield False
        return
    try:
        try:
            fd = os.open(
                name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
                dir_fd=directory,
            )
        except (FileExistsError, PermissionError):
            yield False
            return
        with os.fdopen(fd, "wb") as file:
            try:
                file.write(data)
                file.flush()
                yield True
            finally:
                with suppress(FileNotFoundError):
                    current = os.stat(name, dir_fd=directory, follow_symlinks=False)
                    if os.path.samestat(os.fstat(fd), current):
                        os.unlink(name, dir_fd=directory)
    finally:
        if created:
            with suppress(OSError):
                if os.path.samestat(os.fstat(directory), path.lstat()):
                    path.rmdir()
        os.close(directory)
