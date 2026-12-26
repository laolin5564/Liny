"""State transitions for local merge batches. A command can be replayed after a crash."""

from __future__ import annotations

import hashlib
from pathlib import Path

import changes


def explain(reason: str) -> str:
    return {
        "content": "同一位置在两边都有修改。请对照差异处理冲突，再合并。",
        "branch_changed": "项目已切换分支，切回原分支后可以继续。",
        "path": "文件类型或所在目录已改变。请核对冲突路径，恢复对应的文件或目录后重试。",
        "path_collision": "文件名大小写或 Unicode 表示不同导致重名。请先重命名冲突文件，再重试。",
        "patch_check": "本机文件与补丁不匹配。请先查看差异。",
        "verify": "写回后文件发生变化，请检查本机版本。",
        "local_changes": "合并时本机文件又被修改。可以重试。",
    }.get(reason, "本机修改和这次变更有冲突，请核对文件再重试。")


def key_for(paths):
    return hashlib.sha256(
        b"\0".join(sorted(p.encode("utf-8") for p in paths))
    ).hexdigest()[:32]


def _remaining(t):
    accounted = {
        path
        for batch in t["_batches"].values()
        if batch["status"] in {"applied", "unchanged"}
        for path in batch["paths"]
    }
    return [f["path"] for f in t["files"] if f["path"] not in accounted]


def _summarize(t, undo):
    """Derive the public state from committed batches at every checkpoint."""
    t["written"] = sorted(
        {
            path
            for batch in t["_batches"].values()
            if batch["status"] == "applied"
            for path in batch["changed"]
        }
    )
    if undo:
        if not t["written"]:
            t["merge"] = "reverted"
        elif t["conflicts"] or t["mergeError"]:
            t["merge"] = "undoConflict"
        else:
            t["merge"] = "partial"
    elif t["conflicts"] or _remaining(t):
        if t["written"]:
            t["merge"] = "partial"
        else:
            t["merge"] = "conflict" if t["conflicts"] else "preview"
    else:
        t["merge"] = "applied" if t["written"] else "unchanged"


def _apply(root, stage, t, checkpoint):
    remaining = _remaining(t)
    # The previous call may have committed a *subset* to the file journal but
    # died before updating this turn. Recover that exact key first, even if the
    # user has resolved all other conflicts in the meantime.
    retry = t.get("_applying", [])
    reserved = set(retry)
    if not reserved.issubset(remaining):
        raise ValueError("上次合并的文件清单与任务记录不一致")
    for paths in (retry, [p for p in remaining if p not in reserved]):
        while paths:
            key = key_for(paths)
            t["_applying"] = paths
            checkpoint()
            result = changes.integrate_subset(root, stage, t["branch"], paths, key)
            if result["status"] == "conflict" and result["reason"] in {
                "branch_changed",
                "verify",
            }:
                # A branch switch can prevent access to an already-committed
                # batch. A failed verification can leave a pending file journal.
                # In either case we must keep the key until it can be checked.
                blocked = (
                    _remaining(t)
                    if result["reason"] == "branch_changed"
                    else result["conflicts"] or paths
                )
                t["conflicts"] = sorted(set(t["conflicts"]) | set(blocked))
                t["mergeError"] = explain(result["reason"])
                checkpoint()
                return
            del t["_applying"]
            if result["status"] != "conflict":
                t["_batches"][key] = {
                    "status": result["status"],
                    "paths": paths,
                    "changed": result["changed"],
                }
                checkpoint()
                break
            hard = set(paths).intersection(result["conflicts"])
            if not hard or result["reason"] not in (
                "content",
                "path",
                "local_changes",
            ):
                hard = set(paths)
            t["conflicts"] = sorted(set(t["conflicts"]) | hard)
            t["mergeError"] = explain(result["reason"])
            paths = [p for p in paths if p not in hard]
            if not paths:
                checkpoint()


def apply_changes(stage: Path, t: dict, persist, undo=False):
    """One-click merge/undo. Separate clean files from conflicted files if possible."""
    root = Path(t["project"])
    if not t["files"]:
        raise ValueError("没有可合并的文件")
    groups = t.setdefault("_batches", {})
    t["mergeError"] = ""
    t["conflicts"] = []
    saved = False

    def checkpoint():
        nonlocal saved
        _summarize(t, undo)
        persist()
        saved = True

    try:
        if undo:
            for key, batch in reversed(groups.items()):
                if batch["status"] != "applied":
                    continue
                result = changes.undo_subset(root, stage, t["branch"], key)
                if result["status"] == "conflict":
                    issues = result["conflicts"] or batch["changed"]
                    t["conflicts"] = sorted(set(t["conflicts"]) | set(issues))
                    t["mergeError"] = explain(result["reason"])
                else:
                    batch["status"] = "reverted"
                checkpoint()
        else:
            _apply(root, stage, t, checkpoint)
        if not saved:
            checkpoint()  # Idempotent replay with no pending batches.
    except Exception as exc:
        # Record only verified conflicts. An I/O failure leaves other paths
        # pending, and must never resurrect files from a completed undo.
        t["mergeError"] = str(exc) or type(exc).__name__
        checkpoint()
        raise
