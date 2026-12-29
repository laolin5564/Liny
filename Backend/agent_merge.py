"""Combine finished subagent results into the host agent's private input snapshot."""

import os
import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

import mergekit

_SCRATCH = ".agent-merge-"
_REASONS = {
    "content": "与已并入的其他成员改动冲突",
    "path": "路径类型不受支持，或会覆盖其他内容",
    "path_collision": "文件名仅大小写或 Unicode 表示不同，发生重名冲突",
    "patch_check": "文件内容与补丁不匹配",
    "local_changes": "合并期间副本中的文件发生变化",
    "verify": "合并后的文件与预期结果不一致",
}


def _scan(root, store):
    # The baseline deliberately retains tracked files that match .gitignore.
    with mergekit._storage(store) as (_, repo):
        mergekit._git(root, "read-tree", "--empty", repo=repo)
        names = mergekit._scan(root, repo=repo, ignored=True)
    mergekit._check_names(names)
    return names


def _copy(source, names, target):
    target.mkdir(mode=0o700, exist_ok=True)
    for name in sorted(names):
        path = target / name
        path.parent.mkdir(parents=True, exist_ok=True)
        mergekit._copy(source / name, path, (source / name).lstat().st_mode)


def copy_original(original: Path, base: Path):
    """A private, unfiltered copy of the already captured input for one job."""
    if original.is_symlink() or not original.is_dir():
        raise ValueError("找不到父任务的项目基线")
    if base.exists():
        shutil.rmtree(base)
    # APFS can clone the whole directory in one call, without sharing writable
    # inodes. Other volumes (or a failed recursive clone) use the portable path.
    if mergekit._clone is not None:
        if mergekit._clone(os.fsencode(original), os.fsencode(base), 3) == 0:
            return
        if base.exists():
            shutil.rmtree(base)
    shutil.copytree(original, base, symlinks=True)


def _report(changed=(), conflicts=(), error=""):
    return {"changed": list(changed), "conflicts": list(conflicts), "error": error}


def snapshot(root: Path) -> str:
    """Fingerprint an assembled dependency base, including symlinks and modes."""
    if root.is_symlink() or not root.is_dir():
        raise ValueError("找不到子任务前置基线")
    with TemporaryDirectory(prefix=_SCRATCH, dir=root.parent) as tmp:
        with mergekit._storage(Path(tmp)) as (_, repo):
            mergekit._git(root, "read-tree", "--empty", repo=repo)
            return mergekit._tree(repo, root, mergekit._files(root, repo=repo, ignored=True))


def _check_base(original, initial, base, repo):
    """An independent member must have received the exact captured files."""
    if base.is_symlink() or not base.is_dir():
        raise ValueError("尚未取得完整项目快照")
    received = mergekit._scan(base, repo=repo, ignored=True)
    mergekit._check_names(received)
    drift = initial.keys() ^ received.keys()
    drift.update(
        name for name in initial.keys() & received.keys()
        if mergekit._different(original / name, base / name, initial[name], received[name])
    )
    if drift:
        raise ValueError("子任务基线与项目基线不一致：" + "、".join(sorted(drift)))


def _blocked_paths(names, files):
    """Git apply otherwise reports a generic I/O error for writes below a file."""
    # A deliberate file-to-directory replacement deletes that file first.
    deleted = {item["path"] for item in files if item["kind"] == "deleted"}
    blocked = set()
    for item in files:
        if item["kind"] == "deleted":
            continue
        for parent in Path(item["path"]).parents:
            if str(parent) in names and str(parent) not in deleted:
                blocked.update((str(parent), item["path"]))
    return sorted(blocked)


def _independent(current, names, tree, repo, data):
    """Stage only regular files with an exact old or new match. Otherwise use Git merge."""
    paths = {item["path"] for item in data["files"]}
    if not paths:
        return []
    if any(item["kind"] == "deleted" for item in data["files"]):
        return None
    if mergekit._invalid_local(current, paths):
        return None
    actual = mergekit._current(current, repo, paths)
    if actual == data["new"]:
        return []
    old, new = (mergekit._entries(current, repo, data[t]) for t in ("old", "new"))
    if any(not e.startswith(b"100") for side in (old, new) for e in side.values()):
        return None
    if actual == data["old"]:
        changed = sorted(paths)
    else:
        before = mergekit._entries(current, repo, actual)
        changed = sorted(p for p in paths if before.get(p) != new.get(p))
        if any(before.get(p) != old.get(p) for p in changed):
            return None
    # Alias collisions can involve untouched sibling paths on case-sensitive volumes.
    if paths - names:
        mergekit._check_names(names | paths)
    # Use the immutable preview bytes, not a second read of the member's result.
    mergekit._git(tree, "read-tree", data["new"], repo=repo)
    mergekit._git(tree, "checkout-index", "--all", repo=repo)
    if mergekit._current(tree, repo, paths) != data["new"]:
        raise ValueError(_REASONS["verify"])
    return changed


def _apply(sources, child, tree, scratch, index, expected):
    """Return the report and full replacement file set, or None for a sparse candidate."""
    original, initial, current, names = sources
    base, result = child / "base", child / "result"
    store = scratch / f"merge-{index}"
    try:
        with mergekit._storage(store) as (folder, repo):
            if expected:
                if snapshot(base) != expected:
                    raise ValueError("子任务基线与前置任务的合并快照不一致。")
            else:
                _check_base(original, initial, base, repo)
            data = mergekit._prepare(base, result, folder, repo)
            if not data["invalid"]:
                paths = _blocked_paths(names, data["files"])
                if paths:
                    error = _REASONS["path"] + "：" + "、".join(paths)
                    return _report(conflicts=paths, error=error), None
                if current != original:
                    changed = _independent(current, names, tree, repo, data)
                    if changed is not None:
                        return _report(changed), None
        # Build the first complete private tree, or let the normal three-way
        # merge decide overlaps, deletions, file type changes and link targets.
        _copy(current, names, tree)
        record = mergekit.integrate(tree, base, result, store)
        if record["status"] == "conflict":
            why = _REASONS.get(record["reason"], "无法自动合并以下文件")
            error = f"{why}：" + "、".join(record["conflicts"])
            return _report(conflicts=record["conflicts"], error=error), None
        return _report(record["changed"]), set(_scan(tree, store))
    except mergekit._PathCollision as e:
        return _report(conflicts=sorted(e.paths), error=str(e)), None
    except (OSError, RuntimeError, ValueError) as e:
        return _report(error=f"无法并入子任务 {child}：{e}"), None


def combine(
    stage: Path, children: list[Path], *, original=None, baselines=None, dependencies=None, onto=None
) -> list[dict]:
    """Rebuild stage/base from an original and each child's incremental changes.

    Independent children must match the original exactly. A dependent child
    must match the tree recorded before its dispatch and can only contribute
    if every prerequisite was incorporated into this particular destination.

    With onto, those increments are merged into that newer tree instead of the
    original they were made from. It is copied first and never modified.

    A child is merged completely or not at all. Its files are never modified.
    Only call before the host is dispatched, and never concurrently for one stage.
    """
    stage = Path(stage).resolve(strict=True)
    original = Path(original) if original is not None else stage / "original"
    incorporated = set()
    baselines, dependencies = baselines or {}, dependencies or {}
    if original.is_symlink() or not original.is_dir():
        raise ValueError("找不到父任务的项目基线")
    # Only an interrupted earlier call can have left these behind.
    for stale in stage.glob(_SCRATCH + "*"):
        if stale.is_dir() and not stale.is_symlink():
            shutil.rmtree(stale)

    reports = []
    with TemporaryDirectory(
        prefix=_SCRATCH, dir=stage, ignore_cleanup_errors=True
    ) as tmp:
        scratch = Path(tmp)
        initial = _scan(original, scratch / "scan")
        current, names = original, set(initial)
        if onto is not None:
            names = set(_scan(onto, scratch / "scan-onto"))
            current = scratch / "onto"
            _copy(onto, names, current)
        for index, child in enumerate(children):
            child = Path(child)
            if not incorporated.issuperset(dependencies.get(child.name, ())):
                reports.append(dict(_report(error="前置任务的改动未能并入。"), blocked=True))
                continue
            tree = scratch / f"tree-{index}"
            tree.mkdir(mode=0o700)
            sources = original, initial, current, names
            with TemporaryDirectory(dir=scratch, ignore_cleanup_errors=True) as work:
                report, merged = _apply(
                    sources, child, tree, Path(work), index, baselines.get(child.name)
                )
            reports.append(report)
            if report["error"]:
                shutil.rmtree(tree, ignore_errors=True)
                continue
            if merged is not None:
                if current != original:
                    shutil.rmtree(current, ignore_errors=True)
                current, names = tree, merged
            else:
                # Publish a validated sparse batch only into our private scratch
                # tree. A failed rename aborts assembly before stage/base is touched.
                for name in report["changed"]:
                    target = current / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    (tree / name).replace(target)
                    names.add(name)
                shutil.rmtree(tree, ignore_errors=True)
            incorporated.add(child.name)
        ready = scratch / "ready"
        _copy(current, names, ready)
        output = stage / "base"
        # Directories cannot be exchanged portably. A crash between these renames
        # leaves no base at all, never a partial one, and the next call rebuilds it.
        if os.path.lexists(output):
            output.rename(scratch / "previous")
        ready.rename(output)
    return reports
