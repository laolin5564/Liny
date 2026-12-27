"""Capture a saved worktree and merge a mini's complete result without touching its index."""

import contextlib
import ctypes
import fcntl
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata
import uuid
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import NamedTuple

_SKIPPED = {
    ".git",
    ".hg",
    ".svn",
    ".ssh",
    ".aws",
    ".azure",
    ".kube",
    ".gcloud",
    ".boto",
    ".claude",
    ".codex",
    ".mcp.json",
    ".netrc",
    ".npmrc",
    ".pypirc",
    ".docker",
    "credentials.json",
    "credentials",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    ".ds_store",
    "node_modules",
    "__pycache__",
    ".mypy_cache",
    ".ruff_cache",
    ".pytest_cache",
    ".tox",
    ".venv",
    "venv",
    ".gradle",
    ".build",
    ".next",
    ".nuxt",
    ".cache",
    ".ccmini",
}

# Automatic conflict settlement. The marker is longer than any that Git or a
# hand-written file uses. Larger files and regions are left for a person.
_MARKER = 48
_SETTLE_BYTES = 2 * 1024 * 1024
_SETTLE_CELLS = 4_000_000
_LINE = re.compile(rb"[^\n]*\n|[^\n]+")
# Stop at the third substantive byte, even on a single very long line.
_SUBSTANCE = re.compile(rb"(?:[^0-9A-Za-z\x80-\xff]*[0-9A-Za-z\x80-\xff]){3}")

# A short identifier such as f() also matters when preserving deletions.
_IDENTIFIER = re.compile(rb"[0-9A-Za-z\x80-\xff]")

# Skip generated directories without dropping ordinary scripts like bin/build.
_GENERATED_DIRS = {"target", "dist", "build", "coverage", "deriveddata"}


def _excluded(part, *, directory=True):
    part = part.casefold()
    return (
        part in _SKIPPED
        or (directory and part in _GENERATED_DIRS)
        or part.startswith((".env", "._"))
        or part.endswith((".p12", ".pfx", ".pem", ".key", ".jks", ".keystore", ".pyc"))
    )


def _git(root, *args, repo=None, data=None, ok=(0,), output=None):
    """An isolated Git process, never invoking hooks or the real index for writes."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_CONFIG_NOSYSTEM="1",
        GIT_OPTIONAL_LOCKS="0",
        GIT_LITERAL_PATHSPECS="1",
        GIT_TERMINAL_PROMPT="0",
        GIT_NO_LAZY_FETCH="1",
        LC_ALL="C",
    )
    cmd = [
        "git",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "user.name=Liny",
        "-c",
        "user.email=liny@localhost",
        "-c",
        "core.ignoreCase=false",
        "-c",
        "core.precomposeunicode=true",
        "-c",
        "core.quotepath=false",
        "-c",
        "core.filemode=true",
        "-c",
        "gc.auto=0",
    ]
    if repo is not None:
        cmd.extend(["--git-dir", str(repo), "--work-tree", str(root)])
    proc = subprocess.run(
        [*cmd, *args],
        check=False,
        cwd=root,
        input=data,
        env=env,
        stdout=output if output is not None else subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if proc.returncode not in ok:
        raise RuntimeError(
            proc.stderr.decode(errors="replace").strip() or f"git {args[0]} 执行失败"
        )
    return proc


def _paths(raw):
    return [os.fsdecode(s) for s in raw.split(b"\0") if s]


def branch(root):
    """Return the local branch name, detached commit or '' for plain directories."""
    ref = _git(root, "symbolic-ref", "-q", "HEAD", ok=(0, 1, 128))
    if ref.returncode == 0:
        return ref.stdout.decode().rstrip("\n").removeprefix("refs/heads/")
    if ref.returncode == 1:
        return _git(root, "rev-parse", "HEAD").stdout.decode().strip()
    if b"not a git repository" not in ref.stderr:
        raise ValueError(
            "无法读取本机分支，" + ref.stderr.decode(errors="replace").strip()
        )
    return ""


def _safe_parent(root, name, cache=None):
    name = os.fspath(name)
    folder, _, leaf = name.rpartition("/")
    if (
        leaf in ("", ".", "..")
        or name.startswith("/")
        or _excluded(leaf, directory=False)
    ):
        return False
    # Reuse validated prefixes within this enumeration only. Even in a deep
    # hierarchy, siblings need just one string lookup for their whole parent.
    pending = []
    while folder and (cache is None or (root, folder) not in cache):
        pending.append(folder)
        folder, _, part = folder.rpartition("/")
        if part in ("", ".", "..") or _excluded(part):
            return False
    for folder in reversed(pending):
        parent = root / folder
        if parent.is_symlink() or os.path.lexists(parent / ".git"):
            return False
        if cache is not None:
            cache.add((root, folder))
    return True


def _safe_stamp(root, name, cache=None):
    if not _safe_parent(root, name, cache):
        return None
    path = os.path.join(root, name)
    try:
        stamp = _stamp(path)
        if stat.S_ISREG(stamp.mode):
            return stamp
        if stat.S_ISLNK(stamp.mode):
            target = os.readlink(path)
            if os.path.isabs(target):
                return None
            resolved = Path(path).resolve()
            if not resolved.is_relative_to(root):
                return None
            directory = not resolved.is_file()
            if (
                not _excluded(os.path.basename(name), directory=directory)
                and not any(_excluded(p) for p in resolved.relative_to(root).parts[:-1])
                and (resolved == root or not _excluded(resolved.name, directory=directory))
            ):
                return stamp
    except (FileNotFoundError, NotADirectoryError, RuntimeError):
        return None
    return None


def _safe_file(root, name, cache=None):
    return _safe_stamp(root, name, cache) is not None


def _scan(root, *, repo=None, include=(), ignored=False):
    """Return a new path → lstat map. Never carry observations across scans."""
    # Skip heavy generated directories at enumeration time, not just after the walk.
    patterns = [arg for item in sorted(_SKIPPED) for arg in ("-x", item)]
    for item in sorted(_GENERATED_DIRS):
        patterns.extend(("-x", item + "/"))
    if not ignored:
        patterns.append("--exclude-standard")
    raw = _git(
        root, "ls-files", "--cached", "--others", "-z", *patterns, repo=repo
    ).stdout
    cache = set()
    candidates = {*include, *_paths(raw)}
    # A case-only rename on APFS resolves under *both* spellings. Keep the
    # actual spelling; never confuse an alias with a second real file.
    names = {}
    aliases = {}
    disambiguate = set()
    for name in candidates:
        stamp = _safe_stamp(root, name, cache)
        if stamp is None:
            continue
        names[name] = stamp
        key = _fold(name)
        if key in aliases:
            disambiguate.update((aliases[key], name))
        aliases[key] = name
    listing = {}
    for name in disambiguate:
        if not _exact(root, name, listing):
            del names[name]
    return names


def _files(root, **options):
    return set(_scan(root, **options))


def _fold(path):
    return unicodedata.normalize("NFC", path).casefold()


def _exact(root, path, listing, *, missing_ok=False):
    parent = root
    for part in Path(path).parts:
        if missing_ok and not os.path.lexists(parent / part):
            return True
        if parent not in listing:
            listing[parent] = {
                unicodedata.normalize("NFC", x) for x in os.listdir(parent)
            }
        if unicodedata.normalize("NFC", part) not in listing[parent]:
            return False
        parent /= part
    return True


def _init(location):
    repo = location / "isolated.git"
    if repo.is_symlink():
        raise ValueError("不能将其他目录用作修改记录")
    if not (repo / "HEAD").exists():
        _git(location, "init", "-q", "--bare", "--template=", str(repo))
        # read-tree --empty can cache an implicit tree that git fsck cannot verify.
        _git(location, "mktree", data=b"", repo=repo)
        (repo / "info").mkdir(exist_ok=True)
        # Never transform working-tree bytes, or honor project merge drivers.
        (repo / "info/attributes").write_text(
            "* -text -filter -ident -working-tree-encoding !merge !diff\n"
        )
    # A killed process can leave an index lock in our private scratch repo.
    # Only accessed while holding the store lock, never the user's .git directory.
    (repo / "index.lock").unlink(missing_ok=True)
    for path in (repo / "refs/minicode").glob("**/*.lock"):
        path.unlink(missing_ok=True)
    return repo


class _Stamp(NamedTuple):
    device: int
    inode: int
    size: int
    mtime: int
    ctime: int
    mode: int
    uid: int
    gid: int
    links: int
    flags: int


def _stamp(path):
    s = os.lstat(path)
    return _Stamp(
        s.st_dev,
        s.st_ino,
        s.st_size,
        s.st_mtime_ns,
        s.st_ctime_ns,
        s.st_mode,
        s.st_uid,
        s.st_gid,
        s.st_nlink,
        getattr(s, "st_flags", 0),
    )


def _still_current(source, snapshot, before, after=None):
    if after is None:
        after = _stamp(source)
    if after == before:
        return True
    # macOS can assign a document ID shortly after file creation. Setting
    # UF_TRACKED also bumps ctime. Only accept that exact transition, and
    # verify every byte plus a stable source stamp across the comparison.
    tracked = getattr(stat, "UF_TRACKED", 0) if sys.platform == "darwin" else 0
    if not tracked or before.flags & tracked or not stat.S_ISREG(before.mode):
        return False
    if after != before._replace(flags=before.flags | tracked, ctime=after.ctime):
        return False
    return not _different(source, snapshot) and _stamp(source) == after


class UnappliedBatch(ValueError):
    """The batch has no committed write, even after journal recovery."""


class _InterruptedWrite(Exception):
    def __init__(self, paths, reason):
        self.paths = paths
        self.reason = reason
        super().__init__(reason)


class _PathCollision(ValueError):
    def __init__(self, first, second):
        self.paths = [first, second]
        super().__init__(f"大小写或 Unicode 路径冲突: {first} / {second}")


def _check_names(names):
    seen = {}
    for name in names:
        path = name
        while path:
            key = _fold(path)
            if key in seen:
                if seen[key] != path:
                    raise _PathCollision(seen[key], path)
                break
            seen[key] = path
            path = os.path.dirname(path)


@contextlib.contextmanager
def _lock(root, *, exclusive=True):
    fd = os.open(root, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
        yield
    finally:
        os.close(fd)


@contextlib.contextmanager
def _project_lock(root):
    # A project and any selected subproject may be edited by different chats.
    # Siblings can proceed concurrently. No lock files appear in user worktrees.
    with contextlib.ExitStack() as stack:
        for parent in reversed(root.parents):
            with contextlib.suppress(PermissionError):
                stack.enter_context(_lock(parent, exclusive=False))
        stack.enter_context(_lock(root))
        yield


def _save(folder, name, obj):
    out = folder / name
    temp = folder / ("." + uuid.uuid4().hex)
    try:
        with temp.open("x") as f:
            json.dump(obj, f, ensure_ascii=True, separators=(",", ":"))
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        temp.replace(out)
    finally:
        temp.unlink(missing_ok=True)


def _load(path):
    return json.loads(path.read_text()) if path.exists() else None


_clone = None
if sys.platform == "darwin":
    _clone = getattr(ctypes.CDLL(None), "clonefile", None)
    if _clone:
        _clone.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        _clone.restype = ctypes.c_int


def _copy(src, dst, mode):
    """A private copy on every volume; APFS clones are copy-on-write, never hard links."""
    if stat.S_ISLNK(mode):
        dst.symlink_to(os.readlink(src))
        return
    # CLONE_NOFOLLOW | CLONE_NOOWNERCOPY
    if _clone is None or _clone(os.fsencode(src), os.fsencode(dst), 3) != 0:
        shutil.copyfile(src, dst, follow_symlinks=False)
    actual = dst.lstat().st_mode
    if stat.S_ISLNK(actual):
        raise RuntimeError("复制期间文件变成了符号链接，请重试")
    desired = 0o755 if mode & 0o100 else 0o644
    if stat.S_IMODE(actual) != desired:
        dst.chmod(desired)


def _copy_snapshot(root, dest, stamps):
    names = sorted(stamps)
    for parent in sorted({os.path.dirname(n) for n in names} - {""}):
        (dest / parent).mkdir(parents=True, exist_ok=True)

    def copy_batch(batch):
        for name in batch:
            _copy(root / name, dest / name, stamps[name].mode)

    if len(names) < 256:
        copy_batch(names)
        return
    # Overlap clonefile calls on disjoint files. Keep sibling paths together
    # and wait for every writer, even on error, before validation or cleanup.
    width = (len(names) + 3) // 4
    batches = (names[i : i + width] for i in range(0, len(names), width))
    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(copy_batch, batches))


def capture(root, dest):
    """Capture actual saved files, including untracked files and unstaged edits."""
    if Path(dest).is_symlink():
        raise ValueError("快照目标必须是独立目录")
    root, dest = Path(root).resolve(strict=True), Path(dest).resolve()
    if not root.is_dir() or root == dest or dest.is_relative_to(root):
        raise ValueError("快照目录必须位于项目外")
    dest.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    if dest.exists() and (not dest.is_dir() or any(dest.iterdir())):
        raise ValueError("快照目标应为空")
    with _project_lock(root), tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        ref = branch(root)
        # A plain directory needs a fresh, empty Git index for ignore rules.
        # Both scans only read it. Git projects use their own read-only index.
        repo = None if ref else _init(Path(tmp))
        before = _scan(root, repo=repo)
        _check_names(before)
        copy = Path(tmp) / "snapshot"
        copy.mkdir(mode=0o700)
        _copy_snapshot(root, copy, before)
        after = _scan(root, repo=repo) if branch(root) == ref else None
        if after is None or before.keys() != after.keys() or any(
            s != after[n] and not _still_current(root / n, copy / n, s, after[n])
            for n, s in before.items()
        ):
            raise RuntimeError("创建快照期间项目有变化，请重新发送")
        copy.replace(dest)
    return {
        "files": len(before),
        "bytes": sum(s.size for s in before.values()),
        "branch": ref,
    }


def _tree(repo, root, names):
    _check_names(names)
    if (repo / "index").exists():
        _git(root, "read-tree", "--empty", repo=repo)
    if names:
        entries = b"".join(os.fsencode(s) + b"\0" for s in sorted(names))
        _git(root, "update-index", "--add", "-z", "--stdin", repo=repo, data=entries)
    return _git(root, "write-tree", repo=repo).stdout.strip().decode()


def _entries(root, repo, tree):
    result = {}
    data = _git(root, "ls-tree", "-rz", tree, repo=repo).stdout
    for line in data.split(b"\0"):
        if line:
            mode, name = line.split(b"\t", 1)
            result[os.fsdecode(name)] = mode
    return result


def _open_regular(path, flags):
    # A result file may have been replaced since enumeration.
    return os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK)


def _different(a, b, x=None, y=None):
    x, y = x or _stamp(a), y or _stamp(b)
    if x.size != y.size or (x.mode ^ y.mode) & 0o170100:
        return True
    if stat.S_ISLNK(x.mode):
        return os.readlink(a) != os.readlink(b)
    if x.device == y.device and x.inode == y.inode:
        return False
    # Equal size and timestamps are insufficient, including for APFS clones.
    with open(a, "rb", opener=_open_regular) as left, open(
        b, "rb", opener=_open_regular
    ) as right:
        block = min(1024 * 1024, max(8192, x.size + 1))
        while True:
            chunk = left.read(block)
            if chunk != right.read(block):
                return True
            if not chunk:
                return False


def _prepare(base, result, store, repo):
    """Build immutable preview trees containing *only* paths affected by this job."""
    cache = _load(store / "preview.json")
    if cache is not None:
        return cache
    if (
        not base.is_dir()
        or not result.is_dir()
        or base.is_symlink()
        or result.is_symlink()
    ):
        raise ValueError("尚未取得完整项目快照或修改结果")
    base, result = base.resolve(strict=True), result.resolve(strict=True)
    # A retry may find a partially populated scratch index. A fresh private
    # repository has no index, which already gives us an empty tracked set.
    if (repo / "index").exists():
        _git(base, "read-tree", "--empty", repo=repo)
    original = _scan(base, repo=repo, ignored=True)
    returned = _scan(result, repo=repo, include=original)
    older, newer = original.keys(), returned.keys()
    _check_names(older)
    _check_names(newer)
    folds = {_fold(n) for n in newer}
    parents = {str(p) for n in newer - older for p in Path(n).parents}
    invalid = sorted(
        n
        for n in older - newer
        if os.path.lexists(result / n)
        and _fold(n) not in folds
        and not (
            n in parents and not (result / n).is_symlink() and (result / n).is_dir()
        )
    )
    names = (older ^ newer) | {
        n
        for n in older & newer
        if _different(
            os.path.join(base, n), os.path.join(result, n), original[n], returned[n]
        )
    }
    names.difference_update(invalid)
    old = _tree(repo, base, names & older)
    new = _tree(repo, result, names & newer) if names else old
    stats = b""
    if old != new:
        stats = _git(
            base,
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--numstat",
            "-z",
            old,
            new,
            repo=repo,
        ).stdout
    files = []
    for entry in _paths(stats):
        plus, minus, name = entry.split("\t", 2)
        binary = plus == "-" or minus == "-"
        files.append(
            {
                "path": name,
                "kind": "added"
                if name not in older
                else ("deleted" if name not in newer else "modified"),
                "plus": 0 if binary else int(plus),
                "minus": 0 if binary else int(minus),
                "binary": binary,
            }
        )
    cache = {"old": old, "new": new, "files": files, "invalid": invalid}
    updates = f"update refs/minicode/base {old}\nupdate refs/minicode/result {new}\n"
    _git(store, "update-ref", "--stdin", data=updates.encode(), repo=repo)
    _save(store, "preview.json", cache)
    return cache


@contextlib.contextmanager
def _storage(store):
    if Path(store).is_symlink():
        raise ValueError("修改记录目录不能是符号链接")
    store = Path(store).resolve()
    store.mkdir(mode=0o700, parents=True, exist_ok=True)
    with _lock(store):
        yield store, _init(store)


def preview(base, result, store, path=None):
    with _storage(store) as (directory, repo):
        data = _prepare(base, result, directory, repo)
        if data["invalid"]:
            raise ValueError(
                "以下路径被不受支持的文件或链接占用：" + "、".join(data["invalid"])
            )
        if path is None:
            return data["files"]
        info = next((item for item in data["files"] if item["path"] == path), None)
        if not info:
            raise ValueError("请选择此次修改中的文件")
        if info["binary"]:
            return "二进制文件，无法显示逐行差异。"
        old, new = data["old"], data["new"]
        if any(item["path"].startswith(path + "/") for item in data["files"]):
            # A file converted to a directory would also match its descendants.
            old, new = (
                _subset(repo, directory, _entries(directory, repo, tree), {path})
                for tree in (old, new)
            )
        return _git(
            directory,
            "diff",
            "--no-color",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--unified=3",
            old,
            new,
            "--",
            path,
            repo=repo,
        ).stdout.decode(errors="replace")


def compact(stage):
    """Discard bulk copies only once Git can reconstruct the immutable review."""
    stage = Path(stage).resolve(strict=True)
    if not (stage / "capture.json").is_file():
        raise ValueError("找不到项目快照记录，已保留临时文件")
    with _storage(stage / "integration") as (store, repo):
        data = _load(store / "preview.json")
        if not data or data["invalid"]:
            raise ValueError("尚未取得完整的修改摘要，已保留临时文件")
        paths = [stage / "base", stage / "result"]
        if any(p.is_symlink() or (p.exists() and not p.is_dir()) for p in paths):
            raise ValueError("临时目录已变更，已保留项目快照")
        if any(p.exists() for p in paths):
            for role, commit in (("base", data["old"]), ("result", data["new"])):
                ref = _git(
                    store, "rev-parse", "--verify", f"refs/minicode/{role}", repo=repo
                )
                if ref.stdout.decode().strip() != commit:
                    raise ValueError("修改记录与文件不一致，已保留项目快照")
            _git(
                store,
                "fsck",
                "--full",
                "--strict",
                "--no-dangling",
                "--no-reflogs",
                data["old"],
                data["new"],
                repo=repo,
            )
            for path in paths:
                if path.exists():
                    shutil.rmtree(path)
        return {"compacted": True, "files": len(data["files"])}


def _conflict(store, paths, why):
    info = {
        "status": "conflict",
        "changed": [],
        "conflicts": sorted(paths),
        "reason": why,
    }
    _save(store, "conflict.json", info)
    return info


def _status(record):
    return {k: record[k] for k in ("status", "changed", "conflicts")}


def _subset(repo, root, entries, names):
    _git(root, "read-tree", "--empty", repo=repo)
    data = b"".join(
        entries[n] + b"\t" + os.fsencode(n) + b"\0"
        for n in sorted(names)
        if n in entries
    )
    if data:
        _git(root, "update-index", "-z", "--index-info", repo=repo, data=data)
    return _git(root, "write-tree", repo=repo).stdout.strip().decode()


def _restore_modes(root, record):
    # Git stores only executable vs. non-executable, keep local access permissions.
    for name, mode in record.get("restore_modes", {}).items():
        path = root / name
        if _safe_file(root, name) and stat.S_ISREG(path.lstat().st_mode):
            os.chmod(path, mode, follow_symlinks=False)


def _regular_modes(root, names):
    modes = {}
    for name in names:
        with contextlib.suppress(FileNotFoundError, NotADirectoryError):
            mode = (root / name).lstat().st_mode
            if stat.S_ISREG(mode):
                modes[name] = mode & 0o777
    return modes


def _current(root, repo, paths):
    listing = {}
    names = {n for n in paths if _safe_file(root, n) and _exact(root, n, listing)}
    return _tree(repo, root, names)


def _renames(root, repo, old, new):
    fields = _paths(
        _git(
            root,
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--name-status",
            "--diff-filter=R",
            "--find-renames",
            "-z",
            old,
            new,
            repo=repo,
        ).stdout
    )
    return dict(zip(fields[2::3], fields[1::3], strict=True))


def _related(paths, conflicts, renames):
    """Keep both ends of a move together when a conflict-free subset is retried."""
    blocked = set(conflicts)
    links = list(renames.items())
    spellings = {}
    for name in paths:
        key = _fold(name)
        if key in spellings:
            links.append((name, spellings[key]))
        spellings[key] = name
    links.extend(
        (name, str(p)) for name in paths for p in Path(name).parents if str(p) in paths
    )
    while True:
        size = len(blocked)
        for a, b in links:
            if a in blocked or b in blocked:
                blocked.update((a, b))
        if len(blocked) == size:
            return blocked


def _can_replace_dir(root, name, paths):
    """A directory can become a file only if no unrelated contents will be lost."""
    prefix = name + "/"
    descendants = {p for p in paths if p.startswith(prefix)}
    if not descendants:
        return False
    parents = {str(p) for n in descendants for p in Path(n).parents}
    todo = [root / name]
    while todo:
        path = todo.pop()
        for item in path.iterdir():
            child = str(item.relative_to(root))
            if not item.is_symlink() and item.is_dir():
                if child not in parents:
                    return False
                todo.append(item)
            elif child not in descendants:
                return False
    return True


def _invalid_local(root, paths):
    blocked = set()
    spellings = {}
    listing = {}
    for name in paths:
        spellings.setdefault(_fold(name), set()).add(name)
    for name in paths:
        if not _safe_parent(root, name):
            blocked.add(name)
            continue
        p = root / name
        if not _exact(root, name, listing, missing_ok=True):
            # The two sides of a leaf-only case change refer to one APFS entry.
            # Unrelated aliases and differently spelled parent directories do not.
            group = spellings[_fold(name)]
            if len(group) != 2 or not any(
                os.path.dirname(n) == os.path.dirname(name)
                and os.path.lexists(root / n)
                and _exact(root, n, listing)
                for n in group - {name}
            ):
                blocked.update(group)
        if not os.path.lexists(p):
            continue
        if _safe_file(root, name):
            continue
        if p.is_symlink() or not p.is_dir() or not _can_replace_dir(root, name, paths):
            blocked.add(name)
    return blocked


def _case_moves(root, before, after):
    """Find old and new spellings that the volume resolves to one directory entry."""
    old = {_fold(path): path for path in before.keys() - after.keys()}
    moves = {}
    for name in after.keys() - before.keys():
        prior = old.get(_fold(name))
        if not prior or os.path.dirname(prior) != os.path.dirname(name):
            continue
        try:
            if os.path.samestat((root / prior).lstat(), (root / name).lstat()):
                moves[name] = prior
        except FileNotFoundError:
            # On case-sensitive volumes the normal Git patch does the rename.
            pass
    return moves


def _patch_target(repo, root, target, after, case_moves):
    if not case_moves:
        return target
    # Git cannot check a case-only rename on APFS because the "new" path exists.
    # First patch bytes under the original spelling, then rename the same inode.
    files = {case_moves.get(name, name): entry for name, entry in after.items()}
    return _subset(repo, root, files, files)


def _write_patch(root, repo, path, case_moves):
    if path.stat().st_size:
        _git(root, "apply", "--whitespace=nowarn", str(path), repo=repo)
    for new, old in case_moves.items():
        src, dst = root / old, root / new
        if not os.path.samestat(src.lstat(), dst.lstat()) or _exact(root, new, {}):
            raise RuntimeError("写回时文件名发生了变化，请检查本机版本")
        src.rename(dst)


def _invalid_links(root, repo, before, after):
    """Resolve proposed links against the combined tree, including local-only links."""
    links = {
        _fold(name): os.fsdecode(
            _git(root, "cat-file", "blob", entry.split()[-1].decode(), repo=repo).stdout
        )
        for name, entry in after.items()
        if entry.startswith(b"120000")
    }
    if not links:
        return set()
    touched = {_fold(p) for p in before.keys() | after.keys()}
    proposed = {_fold(p) for p in after}

    def valid(name):
        unresolved = list(reversed(Path(name).parts))
        built = []
        seen = set()
        while unresolved:
            part = unresolved.pop()
            if part == "..":
                if not built:
                    return False
                built.pop()
                continue
            path = Path(*built, part)
            key = _fold(str(path))
            if _excluded(part):
                # Only the last component can be an ordinary file named
                # "build" etc. A proposed file may not yet exist on disk.
                if unresolved or _excluded(part, directory=False):
                    return False
                if key not in proposed and (key in touched or not (root / path).is_file()):
                    return False
            target = links.get(key)
            if target is None and key not in touched and (root / path).is_symlink():
                target = os.readlink(root / path)
            if target is None:
                built.append(part)
            else:
                if os.path.isabs(target) or key in seen:
                    return False
                seen.add(key)
                unresolved.extend(reversed(Path(target).parts))
        return True

    return {name for name in after if _fold(name) in links and not valid(name)}


def _make_patch(root, repo, path, current, target):
    # A large binary patch need not be held twice in the GUI helper's memory.
    with path.open("wb") as f:
        _git(
            root,
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--binary",
            "--full-index",
            "--no-renames",
            current,
            target,
            repo=repo,
            output=f,
        )
    if current == target:
        return True
    check = _git(
        root,
        "apply",
        "--check",
        "--whitespace=nowarn",
        str(path),
        repo=repo,
        ok=(0, 1, 128),
    )
    return check.returncode == 0


def _protect(root, repo, before, after):
    # Keep the actual local versions reachable even after private-repo maintenance.
    updates = "".join(
        f"update refs/minicode/history/{oid} {oid}\n" for oid in {before, after}
    )
    _git(root, "update-ref", "--stdin", data=updates.encode(), repo=repo)


def _write_checked(root, repo, patch, moves, rec, paths, target):
    """Keep the observed progress of a failed attempt separate from its intent."""
    try:
        _write_patch(root, repo, patch, moves)
    except RuntimeError:
        # Git may have rejected the whole patch because another writer
        # just produced one of the expected files. Do not claim that file.
        raise
    except BaseException:
        # Keep a snapshot at the point of an interrupted I/O operation.
        # A hard kill may leave only the original intent.
        with contextlib.suppress(OSError, RuntimeError, ValueError):
            names = set(rec["changed"])
            if not _invalid_local(root, names):
                rec["observed_tree"] = _current(root, repo, names)
                rec["observed_modes"] = _regular_modes(root, names)
                _save(patch.parent, "pending.json", rec)
        raise
    _restore_modes(root, rec)
    if _current(root, repo, paths) != target:
        return False
    # Persist a receipt before committing state. A subsequent user edit is
    # then handled by three-way undo, without reapplying the original modes.
    rec.pop("observed_tree", None)
    rec.pop("observed_modes", None)
    rec["verified"] = True
    _save(patch.parent, "pending.json", rec)
    return True


def _reconcile(root, store, repo, rec, *, undo=False, expected=None):
    """Finish a known partial write. Refuse to replace anything edited since the interruption."""
    names = set(rec["changed"])
    if _invalid_local(root, names):
        raise RuntimeError("上次写回中断，文件类型已发生变化，请检查本次写回记录")
    trees = [_entries(root, repo, tree) for tree in (rec["before"], rec["after"])]
    before, after = ({n: t[n] for n in names if n in t} for t in trees)
    current = _current(root, repo, names)
    actual = _entries(root, repo, current)
    if actual == before:
        # A user may have removed a newly created file or restored a deletion
        # since the failed write. That is not an untouched worktree.
        same_direction = undo == (rec["status"] == "reverted")
        if same_direction and rec.get("observed_tree", current) != current:
            raise _InterruptedWrite(names, "unconfirmed_write")
        return False
    if (undo and rec["status"] == "applied") or actual == after:
        # The verified case was handled in _state. A matching file alone
        # cannot prove ownership, even on a forward retry.
        raise _InterruptedWrite(names, "unconfirmed_write")
    aliases = rec.get("case_moves", {})
    intermediate = {old: after[new] for new, old in aliases.items()}
    if any(
        actual.get(n)
        not in (before.get(n), after.get(n), intermediate.get(n, after.get(n)))
        for n in names
    ) or any(old not in actual and new not in actual for new, old in aliases.items()):
        raise RuntimeError("上次写回中断且文件另有变化，请检查本次写回记录和补丁")
    if rec.get("observed_tree") != current:
        raise _InterruptedWrite(names, "unconfirmed_write")
    patch = store / "resume.patch"
    target = _subset(repo, root, after, names)
    case_moves = _case_moves(root, actual, after)
    projected = _patch_target(repo, root, target, after, case_moves)
    if (
        _invalid_links(root, repo, actual, after)
        or not _make_patch(root, repo, patch, current, projected)
        or _current(root, repo, names) != current
    ):
        raise RuntimeError("上次写回中断，请检查文件与本次补丁")
    # Untouched files may have been chmod'ed before we observed the failure.
    if _regular_modes(root, names) != rec["observed_modes"] or any(
        actual.get(n) == before.get(n) and rec["observed_modes"].get(n) != mode
        for n, mode in rec.get("original_modes", {}).items()
    ):
        raise _InterruptedWrite(names, "unconfirmed_write")
    # Resuming the batch restores modes for already patched files, too.
    # Do not grant read/write permissions removed before the failure.
    if any(
        (mode & ~rec["observed_modes"][n] & 0o666)
        for n, mode in rec.get("restore_modes", {}).items()
        if n in rec["observed_modes"] and actual.get(n) == after.get(n)
    ):
        raise _InterruptedWrite(names, "unconfirmed_write")
    if expected is not None and branch(root) != expected:
        raise _InterruptedWrite(names, "branch_changed")
    if not _write_checked(root, repo, patch, case_moves, rec, names, target):
        raise RuntimeError("恢复写回时本机文件有变化，请检查修改")
    return True


def _state(root, store, repo, requested=None, *, undo=False, expected=None):
    path = store / "state.json"
    pending = store / "pending.json"
    if pending.exists():
        rec = _load(pending)
        if rec["root"] != str(root):
            raise ValueError("原任务属于其他工作树")
        if requested is not None and set(rec["paths"]) != requested:
            raise ValueError("该批次已用于其他文件")
        # A crash between committing state and retiring the journal needs
        # no reconciliation. Later local edits belong to the three-way merge.
        if _load(path) != rec and (
            rec.get("verified")
            or _reconcile(root, store, repo, rec, undo=undo, expected=expected)
        ):
            _save(store, "state.json", rec)
        pending.unlink()
    rec = _load(path)
    if rec and rec["root"] != str(root):
        raise ValueError("原任务属于其他工作树")
    return rec


def _drift(root, repo, paths, before, moves, modes=None):
    unsafe = _invalid_local(root, paths)
    if unsafe:
        return _related(paths, unsafe, moves)
    actual = _entries(root, repo, _current(root, repo, paths))
    drift = {p for p in paths if actual.get(p) != before.get(p)}
    if modes:
        current = _regular_modes(root, modes)
        drift.update(p for p in modes if current.get(p) != modes[p])
    return _related(paths, drift, moves) if drift else set()


def _lcs(a, b):
    """Length of the longest common subsequence of two lists of lines."""
    if len(a) < len(b):
        a, b = b, a
    head = 0
    while head < len(b) and a[head] == b[head]:
        head += 1
    tail = 0
    while tail < len(b) - head and a[-1 - tail] == b[-1 - tail]:
        tail += 1
    if head + tail == len(b):
        return len(b)

    # Bit-parallel LCS. Store one bit wherever the DP row increases by one.
    # Each subtraction borrows up to the first match or previous increase
    # in each interval. Keep every position of a repeated line in its mask.
    masks = {}
    for j in range(head, len(b) - tail):
        masks[b[j]] = masks.get(b[j], 0) | (1 << (j - head))
    row = 0
    for i in range(head, len(a) - tail):
        matches = masks.get(a[i])
        if matches:
            candidates = row | matches
            row = candidates & ~(candidates - ((row << 1) | 1))
    return head + tail + row.bit_count()


def _includes(origin, inner, outer):
    """Whether outer already carries every edit that turned origin into inner.

    Require a shortest insert/delete path, monotone line counts, and the
    same relative order for all lines retained between inner and outer.
    """
    if (len(origin) + len(inner)) * (len(inner) + len(outer)) > _SETTLE_CELLS:
        return False
    original, edited = Counter(origin), Counter(inner)
    added = edited - original
    # A lone brace or blank line also occurs in unrelated code by coincidence.
    if added and not any(_SUBSTANCE.match(line) for line in added):
        return False
    common = _lcs(origin, outer)
    retained = _lcs(inner, outer)
    if len(inner) + common != _lcs(origin, inner) + retained:
        return False
    if not common:
        # With disjoint endpoints the shortest path cannot move a line.
        return True
    # A shortest path may delete B and then reinsert it in a new position
    # (AB -> A -> BA). That would undo a deletion, not include it.
    final = Counter(outer)
    if any(final[line] < edited[line] for line in added):
        return False
    if any(final[line] > edited[line] for line in original - edited):
        return False
    return retained == sum((edited & final).values())


def _settle_text(scratch, mine, origin, theirs, git):
    """Merge one file whose conflicts each have a side that contains the other.

    Every conflicting region is taken verbatim from one side. Returns None if
    any region holds two edits that really differ.
    """
    marks = [c * _MARKER for c in (b"<", b"|", b"=", b">")]
    for data in (mine, origin, theirs):
        if (
            len(data) > _SETTLE_BYTES
            or b"\0" in data
            or (data and not data.endswith(b"\n"))
            or any(data.startswith(m) or b"\n" + m in data for m in marks)
        ):
            return None
    names = []
    for label, data in (("mine", mine), ("origin", origin), ("theirs", theirs)):
        names.append(str(scratch / label))
        Path(names[-1]).write_bytes(data)
    # The exit status counts the conflicts. Errors are negative or above 127.
    text = git(
        "merge-file", "-p", "--diff3", f"--marker-size={_MARKER}", *names,
        ok=range(128),
    ).stdout
    begin, middle, divider, end = marks
    merged, sides, part = [], None, 0
    mine_only, theirs_only, removed = set(), set(), set()
    for line in _LINE.findall(text):
        if sides is None:
            if line.startswith(begin):
                sides, part = ([], [], []), 0
            else:
                merged.append(line)
        elif part == 0 and line.startswith(middle):
            part = 1
        elif part == 1 and line.rstrip(b"\r\n") == divider:
            part = 2
        elif part == 2 and line.startswith(end):
            ours, old, new = sides
            if _includes(old, new, ours):
                merged += ours
            elif _includes(old, ours, new):
                merged += new
            else:
                return None
            # Git may split a move across two conflicts. Accepting a deletion
            # in one and an insertion in the other can silently reorder code.
            left, right = Counter(ours), Counter(new)
            removed.update(Counter(old) - (left & right))
            mine_only.update(left - right)
            theirs_only.update(right - left)
            sides = None
        else:
            sides[part].append(line)
    if sides is not None or any(_IDENTIFIER.search(s) for s in mine_only & theirs_only):
        return None
    # A move can also straddle a conflict and a clean hunk. Preserve
    # whole-file deletions even if a clean insertion restores that line.
    removed = {line for line in removed if _IDENTIFIER.search(line)}
    if removed:
        def counts(data):
            return Counter(
                row for match in _LINE.finditer(data) if (row := match.group()) in removed
            )

        final = Counter(row for row in merged if row in removed)
        old = counts(origin)
        for side in (mine, theirs):
            actual = counts(side)
            if any(final[line] > actual[line] for line in old - actual):
                return None
    return b"".join(merged)


def _settle(root, repo, store, trees, merged, conflicts):
    """Resolve the conflicts in which one side repeats the other's edit and adds more.

    Returns the tree to write, or None and the paths that still need a person.
    """

    def git(*args, **kw):
        return _git(root, *args, repo=repo, **kw)

    origin, mine, theirs, result = (
        _entries(root, repo, tree) for tree in (*trees, merged)
    )
    fixed, remaining = {}, []
    with tempfile.TemporaryDirectory(prefix="settle-", dir=store) as scratch:
        for name in dict.fromkeys(conflicts):
            entries = [side.get(name, b"") for side in (mine, origin, theirs)]
            # Deletions, links, renames and type changes stay with the user.
            if not all(e.startswith(b"100") for e in (*entries, result.get(name, b""))):
                remaining.append(name)
                continue
            text = _settle_text(
                Path(scratch),
                *(git("cat-file", "blob", e.split()[2].decode()).stdout for e in entries),
                git,
            )
            if text is None:
                remaining.append(name)
                continue
            oid = git("hash-object", "-w", "--stdin", data=text).stdout.strip()
            # Only one side can have changed the executable bit of a regular file.
            mode = entries[2][:6] if entries[0][:6] == entries[1][:6] else entries[0][:6]
            fixed[name] = mode + b" blob " + oid
    if remaining or not fixed:
        return None, remaining
    git("read-tree", merged)
    data = b"".join(
        entry + b"\t" + os.fsencode(name) + b"\0" for name, entry in fixed.items()
    )
    git("update-index", "-z", "--index-info", data=data)
    return git("write-tree").stdout.strip().decode(), []


def _lost_deletions(git, store, origin, mine, theirs, merged):
    """Git can merge a deletion and a move as a clean delete plus reinsert.

    Check only regular files where both sides changed the original content,
    yet one side's bytes became the entire result.
    """
    suspects = {}
    for name in origin.keys() & mine.keys() & theirs.keys() & merged.keys():
        entries = origin[name], mine[name], theirs[name], merged[name]
        if not all(entry.startswith(b"100") for entry in entries):
            continue
        base, left, right, final = (entry.split()[2] for entry in entries)
        if base in (left, right) or left == right or final not in (left, right):
            continue
        suspects[name] = (base, left if final == right else right, final)
    if not suspects:
        return set()

    # One Git process per batch. Keep memory bounded even for large blobs.
    blocked = set()
    request = b"".join(oid + b"\n" for row in suspects.values() for oid in row)
    with tempfile.TemporaryFile(dir=store) as stream:
        git("cat-file", "--batch", data=request, output=stream)
        stream.seek(0)
        for name, ids in suspects.items():
            counts = []
            for oid in ids:
                obj, kind, size = stream.readline().split()
                if obj != oid or kind != b"blob":
                    raise RuntimeError("无法核对合并文件")
                length = int(size)
                if length > _SETTLE_BYTES:
                    stream.seek(length + 1, os.SEEK_CUR)
                    continue
                data = stream.read(length)
                if stream.read(1) != b"\n":
                    raise RuntimeError("无法核对合并文件")
                if b"\0" not in data:
                    counts.append(Counter(m.group() for m in _LINE.finditer(data)))
            if len(counts) == 3:
                old, other, result = counts
                if any(result[s] > other[s] and _IDENTIFIER.search(s) for s in old - other):
                    blocked.add(name)
    return blocked


def _apply(root, store, repo, base_tree, other_tree, reverting, previous, expected):
    def git(*args, **kw):
        return _git(root, *args, repo=repo, **kw)

    def commit(tree, label, *parent):
        return git("commit-tree", tree, *parent, "-m", label).stdout.strip().decode()

    old_entries, new_entries = (
        _entries(root, repo, t) for t in (base_tree, other_tree)
    )
    paths = old_entries.keys() | new_entries.keys()
    if reverting and set(previous["changed"]) != paths:
        # A path already matching Claude's version did not contribute any writes.
        # A subsequent type change there cannot obstruct undoing the real patch.
        paths = set(previous["changed"])
        old_entries, new_entries = (
            {n: e for n, e in entries.items() if n in paths}
            for entries in (old_entries, new_entries)
        )
        base_tree, other_tree = (
            _subset(repo, root, entries, paths)
            for entries in (old_entries, new_entries)
        )
    base = commit(base_tree, "Base")
    moves = {}
    if (
        old_entries.keys() - new_entries.keys()
        and new_entries.keys() - old_entries.keys()
    ):
        moves = _renames(root, repo, base_tree, other_tree)
    invalid = _invalid_local(root, paths)
    if invalid:
        return _conflict(store, _related(paths, invalid, moves), "path")
    current = _current(root, repo, paths)
    left = commit(current, "Local", "-p", base)
    right = commit(other_tree, "Claude", "-p", base)
    r = git(
        "merge-tree",
        "--write-tree",
        "--name-only",
        "--no-messages",
        "-z",
        left,
        right,
        ok=(0, 1),
    )
    merged, *conflicts = _paths(r.stdout)
    if r.returncode:
        merged, conflicts = _settle(
            root, repo, store, (base_tree, current, other_tree), merged, conflicts
        )
        if merged is None:
            # The caller retries the settled files as a batch of their own.
            return _conflict(
                store, _related(paths, conflicts or paths, moves), "content"
            )
    before, after = (_entries(root, repo, t) for t in (current, merged))
    _check_names(after)
    lost = _lost_deletions(git, store, old_entries, before, new_entries, after)
    if lost:
        return _conflict(store, _related(paths, lost, moves), "content")
    changed = sorted(
        p for p in set(before) | set(after) if before.get(p) != after.get(p)
    )
    if not set(changed).issubset(paths):
        return _conflict(store, changed, "path")
    invalid = _invalid_links(root, repo, before, after)
    if invalid:
        return _conflict(store, _related(paths, invalid, moves), "path")
    state = "reverted" if reverting else ("applied" if changed else "unchanged")
    record = {
        "status": state,
        "changed": changed,
        "conflicts": [],
        "root": str(root),
        "before": current,
        "after": merged,
        "paths": previous["paths"] if reverting else sorted(paths),
    }
    if changed:
        patch = store / ("undo.patch" if reverting else "apply.patch")
        aliases = _case_moves(root, before, after)
        moves.update(aliases)
        record["case_moves"] = aliases
        projected = _patch_target(repo, root, merged, after, aliases)
        if not _make_patch(root, repo, patch, current, projected):
            drift = _drift(root, repo, paths, before, moves)
            if drift:
                return _conflict(store, drift, "local_changes")
            return _conflict(store, changed, "patch_check")
        previous_modes = (previous or {}).get("original_modes", {})
        original_modes = {
            name: (root / name).lstat().st_mode & 0o777
            for name in changed
            if name in before and before[name].startswith(b"100")
        }
        restore = {}
        for name in changed:
            if name not in after or not after[name].startswith(b"100"):
                continue
            prior = name if name in original_modes else moves.get(name)
            if prior in original_modes:
                mode = original_modes[prior]
                if before[prior][:6] != after[name][:6]:
                    if name in previous_modes:
                        mode = (mode & ~0o111) | (previous_modes[name] & 0o111)
                    elif after[name].startswith(b"100755"):
                        mode |= 0o100 | ((mode & 0o044) >> 2)
                    else:
                        mode &= ~0o111
                restore[name] = mode
            elif name in previous_modes:
                restore[name] = previous_modes[name]
        record.update(original_modes=original_modes, restore_modes=restore)
        _protect(root, repo, current, merged)
        _save(store, "pending.json", record)
        # Check once more after writing the durable intent. An editor is not a
        # participant in our locks and may save at any point in the preparation.
        drift = _drift(root, repo, paths, before, moves, original_modes)
        if drift:
            (store / "pending.json").unlink()
            return _conflict(store, drift, "local_changes")
        if expected is not None and branch(root) != expected:
            (store / "pending.json").unlink()
            return _conflict(store, changed, "branch_changed")
        if not _write_checked(root, repo, patch, aliases, record, paths, merged):
            return _conflict(store, changed, "verify")
    _save(store, "state.json", record)
    (store / "pending.json").unlink(missing_ok=True)
    (store / "conflict.json").unlink(missing_ok=True)
    return _status(record)


def _operate(
    root,
    store,
    *,
    base=None,
    result=None,
    undo=False,
    expected=None,
    subset=None,
    key=None,
):
    root = Path(root).resolve(strict=True)
    if Path(store).is_symlink():
        raise ValueError("修改记录目录不能是符号链接")
    store = Path(store).resolve()
    if root.is_relative_to(store) or any(
        store.is_relative_to(Path(t).resolve()) for t in (root, base, result) if t
    ):
        raise ValueError("合并记录目录必须位于项目和快照外")
    if key is not None and (
        not isinstance(key, str)
        or not key
        or any(c not in "0123456789abcdef" for c in key)
    ):
        raise ValueError("无效批次编号")
    with _project_lock(root), _storage(store) as (shared, repo):
        store = shared if key is None else shared / "batches" / key
        store.mkdir(mode=0o700, exist_ok=True, parents=True)
        if expected is not None and branch(root) != expected:
            return _conflict(store, [], "branch_changed")
        try:
            prev = _state(
                root, store, repo, None if subset is None else set(subset),
                undo=undo, expected=expected,
            )
            if undo:
                if not prev:
                    raise UnappliedBatch("该批次尚未成功写回")
                if prev["status"] != "applied":
                    return _status(prev)
                return _apply(
                    root,
                    store,
                    repo,
                    prev["after"],
                    prev["before"],
                    True,
                    prev,
                    expected,
                )
            data = _prepare(base, result, shared, repo)
            if data["invalid"]:
                return _conflict(store, data["invalid"], "path")
            old, new = data["old"], data["new"]
            if subset is not None:
                names = set(subset)
                available = {item["path"] for item in data["files"]}
                if not names or not names.issubset(available):
                    raise ValueError("请选择本次修改中的文件")
                if prev and names != set(prev["paths"]):
                    raise ValueError("该批次已用于其他文件")
                if names != available:
                    old, new = (
                        _subset(repo, root, _entries(root, repo, tree), names)
                        for tree in (old, new)
                    )
            if prev and prev["status"] != "reverted":
                return _status(prev)
            return _apply(root, store, repo, old, new, False, prev, expected)
        except _InterruptedWrite as conflict:
            return _conflict(store, conflict.paths, conflict.reason)
        except _PathCollision as conflict:
            return _conflict(store, conflict.paths, "path_collision")


def integrate(root, base, result, store, *, expected=None, paths=None, key=None):
    root, base, result = Path(root).resolve(strict=True), Path(base), Path(result)
    return _operate(
        root, store, base=base, result=result, expected=expected, subset=paths, key=key
    )


def undo(root, store, *, expected=None, key=None):
    return _operate(root, store, undo=True, expected=expected, key=key)
