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


def _names(root, store):
    # The baseline deliberately retains tracked files that match .gitignore.
    with mergekit._storage(store) as (_, repo):
        mergekit._git(root, "read-tree", "--empty", repo=repo)
        names = mergekit._files(root, repo=repo, ignored=True)
    mergekit._check_names(names)
    return names


def _copy(source, names, target):
    target.mkdir(mode=0o700)
    for name in sorted(names):
        path = target / name
        path.parent.mkdir(parents=True, exist_ok=True)
        mergekit._copy(source / name, path, (source / name).lstat().st_mode)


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


def _apply(original, child, tree, scratch, index, expected):
    """Merge one child into a disposable tree. Return its report and new file list."""
    try:
        if expected:
            if snapshot(child / "base") != expected:
                raise ValueError("子任务基线与前置任务的合并快照不一致。")
        else:
            drift = mergekit.preview(original, child / "base", scratch / f"check-{index}")
            if drift:
                paths = "、".join(item["path"] for item in drift)
                raise ValueError(f"子任务基线与项目基线不一致：{paths}")
        record = mergekit.integrate(
            tree, child / "base", child / "result", scratch / f"merge-{index}"
        )
        if record["status"] == "conflict":
            why = _REASONS.get(record["reason"], "无法自动合并以下文件")
            error = f"{why}：" + "、".join(record["conflicts"])
            return _report(conflicts=record["conflicts"], error=error), None
        return _report(record["changed"]), _names(tree, scratch / "scan")
    except mergekit._PathCollision as e:
        return _report(conflicts=sorted(e.paths), error=str(e)), None
    except (OSError, RuntimeError, ValueError) as e:
        return _report(error=f"无法并入子任务 {child}：{e}"), None


def combine(
    stage: Path, children: list[Path], *, original=None, baselines=None, dependencies=None
) -> list[dict]:
    """Rebuild stage/base from an original and each child's incremental changes.

    Independent children must match the original exactly. A dependent child
    must match the tree recorded before its dispatch and can only contribute
    if every prerequisite was incorporated into this particular destination.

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
        current, names = original, _names(original, scratch / "scan")
        for index, child in enumerate(children):
            child = Path(child)
            if not incorporated.issuperset(dependencies.get(child.name, ())):
                reports.append(dict(_report(error="前置任务的改动未能并入。"), blocked=True))
                continue
            # A failed write may be partial, so each child gets its own copy.
            tree = scratch / f"tree-{index}"
            _copy(current, names, tree)
            report, merged = _apply(
                original, child, tree, scratch, index, baselines.get(child.name)
            )
            reports.append(report)
            if merged is not None:
                current, names = tree, merged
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
