"""Local Liny project snapshots and reviewable, reversible file changes."""

from pathlib import Path

import mergekit


def capture(root: Path, base: Path) -> dict:
    root, base = Path(root).resolve(strict=True), Path(base)
    info = mergekit.capture(root, base)
    if base.name == "base":
        mergekit._save(base.parent, "capture.json", {**info, "root": str(root)})
    return info


def summary(stage: Path) -> list[dict]:
    stage = Path(stage)
    return mergekit.preview(stage / "base", stage / "result", stage / "integration")


def compact(stage: Path) -> dict:
    """Keep only changed file versions, the review, and the undo journals."""
    return mergekit.compact(stage)


def diff(stage: Path, path: str) -> str:
    if (
        not isinstance(path, str)
        or not path
        or Path(path).is_absolute()
        or ".." in Path(path).parts
    ):
        raise ValueError("请选择本次修改中的文件")
    stage = Path(stage)
    return mergekit.preview(
        stage / "base", stage / "result", stage / "integration", path
    )


def _modify(root, stage, branch, *, reverse=False, paths=None, key=None):
    root, stage = Path(root).resolve(strict=True), Path(stage)
    info = mergekit._load(stage / "capture.json")
    if info and info["root"] != str(root):
        raise ValueError("本次修改属于另一个项目目录")
    if info and info["branch"] != branch:
        raise ValueError("提供的分支与原始项目快照不符")
    store = stage / "integration"
    if reverse:
        record = mergekit.undo(root, store, expected=branch, key=key)
    else:
        record = mergekit.integrate(
            root,
            stage / "base",
            stage / "result",
            store,
            expected=branch,
            paths=paths,
            key=key,
        )
    return {"reason": "", **record}


def integrate(root: Path, stage: Path, branch: str) -> dict:
    return _modify(root, stage, branch)


def undo(root: Path, stage: Path, branch: str) -> dict:
    return _modify(root, stage, branch, reverse=True)


def integrate_subset(
    root: Path, stage: Path, branch: str, paths: list[str], key: str
) -> dict:
    if (
        not key
        or not isinstance(paths, list)
        or not all(isinstance(p, str) for p in paths)
    ):
        raise ValueError("请选择本批文件并指定批次编号")
    return _modify(root, stage, branch, paths=paths, key=key)


def undo_subset(root: Path, stage: Path, branch: str, key: str) -> dict:
    if not key:
        raise ValueError("请指定撤回的批次编号")
    return _modify(root, stage, branch, reverse=True, key=key)


def editor_copy(stage: Path, directory: Path, path: str) -> Path:
    """Open an editable draft without ever changing the reviewed Git objects."""
    if not isinstance(path, str) or not path or Path(path).is_absolute() or ".." in Path(path).parts:
        raise ValueError("请选择候选文件。")
    with mergekit._storage(stage / "integration") as (store, repo):
        info = mergekit._load(store / "preview.json")
        if not info or info.get("invalid"):
            raise ValueError("候选记录不完整。")
        entry = mergekit._entries(store, repo, info["new"]).get(path, b"").split()
        if len(entry) != 3 or entry[0] not in (b"100644", b"100755") or entry[1] != b"blob":
            raise ValueError("此版本没有可编辑的常规文件。")
        directory.mkdir(exist_ok=True, parents=True)
        if directory.is_symlink() or not mergekit._safe_parent(directory, path):
            raise ValueError("候选副本目录无效。")
        result = directory / path
        if result.is_symlink():
            raise ValueError("候选副本路径已改变。")
        if not result.exists():
            data = mergekit._git(store, "cat-file", "blob", entry[2].decode("ascii"), repo=repo).stdout
            result.parent.mkdir(exist_ok=True, parents=True)
            with result.open("xb") as out:
                out.write(data)
        return result
