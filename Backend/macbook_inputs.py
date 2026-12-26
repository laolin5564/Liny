"""Supply local dependencies to a disposable Mac command workspace only."""

import errno
import os
from pathlib import Path
import re
import shutil
import stat

import mergekit

_DEPS = {"node_modules", ".venv", "venv"}
_SKIP = {".git", ".hg", ".svn", ".cache", "__pycache__", ".pytest_cache"}
_OUTPUT = {".turbo", ".output", ".vite", ".parcel-cache", "logs", "tmp", "out"}


def _file(src, dst):
    # Preserve executable bits and private file modes. Never hard-link files
    # into a directory where a build tool might update them in place.
    clone = mergekit._clone
    if clone and clone(os.fsencode(src), os.fsencode(dst), 3) == 0:
        return
    with os.fdopen(
        os.open(src, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb"
    ) as f:
        mode = os.fstat(f.fileno()).st_mode
        if not stat.S_ISREG(mode):
            raise ValueError("复制期间 Mac 本地依赖发生变化，请重试。")
        with open(dst, "xb") as out:
            os.fchmod(out.fileno(), mode & 0o777)
            shutil.copyfileobj(f, out)


def _link(src, dst, project, workspace, dependency):
    """Map npm links into the working copy, even for local workspace packages."""
    try:
        target = src.resolve(strict=True)
    except OSError as error:
        if error.errno in {errno.ENOENT, errno.ENOTDIR, errno.ELOOP}:
            return  # A dangling dependency alias isn't a local input.
        raise
    if target.is_relative_to(project):
        relative = target.relative_to(project)
        if any(part.casefold() in _SKIP for part in relative.parts):
            return
        mapped = workspace / relative
        if mapped.resolve().is_relative_to(workspace):
            dst.symlink_to(os.path.relpath(mapped, dst.parent))
    elif (
        dependency.name.casefold() in {".venv", "venv"}
        and src.parent == dependency / "bin"
        and re.fullmatch(r"python[0-9.]*t?", src.name)
        and target.is_file()
        and os.access(target, os.X_OK)
    ):
        # A standard venv links to the host interpreter outside the project.
        _file(target, dst)


def _dependencies(src, dst, project, workspace, dependency, check):
    """Copy an absent dependency tree once. Do not enumerate it during discovery."""
    os.mkdir(dst, mode=0o700)
    with os.scandir(src) as entries:
        for index, entry in enumerate(entries):
            if check and index % 128 == 0:
                check()
            if entry.name.casefold() in _SKIP:
                continue
            out = os.path.join(dst, entry.name)
            if entry.is_file(follow_symlinks=False):
                _file(entry.path, out)
            elif entry.is_dir(follow_symlinks=False):
                _dependencies(entry.path, out, project, workspace, dependency, check)
            elif entry.is_symlink():
                _link(Path(entry.path), Path(out), project, workspace, dependency)


def _inputs(project, base, workspace, check, relative=Path()):
    if check:
        check()
    source = project / relative
    if relative.parts and os.path.lexists(source / ".git"):
        return  # Nested checkout.
    with os.scandir(source) as entries:
        for entry in entries:
            name = entry.name.casefold()
            folder = entry.is_dir(follow_symlinks=False)
            if folder:
                if name not in _DEPS and (name in _OUTPUT or mergekit._excluded(name)):
                    continue
            elif not (
                (name.startswith(".env") or name.endswith(".env"))
                and entry.is_file(follow_symlinks=False)
            ):
                continue
            path = relative / entry.name
            old, out = base / path, workspace / path
            if folder and name not in _DEPS:
                if out.is_symlink() or (out.exists() and not out.is_dir()):
                    continue
                if old.is_symlink() or (old.exists() and not out.is_dir()):
                    continue  # A directory removed by the mini stays removed.
                _inputs(project, base, workspace, check, path)
            elif not os.path.lexists(old) and not os.path.lexists(out):
                # This also handles an entirely ignored work/ containing dev.env.
                out.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                if folder:
                    _dependencies(
                        entry.path, out, project, workspace, Path(entry.path), check
                    )
                else:
                    _file(entry.path, out)


def hydrate(project: Path, base: Path, workspace: Path, *, check=None) -> None:
    """Fill missing local inputs without changing the snapshot or the user's files."""
    if workspace.is_symlink():
        raise ValueError("Mac 命令工作目录不能是符号链接。")
    try:
        project, base, workspace = (
            p.resolve(strict=True) for p in (project, base, workspace)
        )
        if not all(p.is_dir() for p in (project, base, workspace)) or any(
            workspace.is_relative_to(p) or p.is_relative_to(workspace)
            for p in (project, base)
        ):
            raise ValueError("Mac 命令需要独立于项目和快照的临时工作目录。")
        _inputs(project, base, workspace, check)
    except OSError as error:
        raise RuntimeError(
            f"无法准备 Mac 本地依赖和开发配置，请检查权限和磁盘空间。{error.strerror}"
        ) from error
