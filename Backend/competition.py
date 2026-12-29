"""One saved project per contest. Test materialized candidates, never a mutable checkout."""

from __future__ import annotations

import contextlib
import os
from pathlib import Path
import re
import shutil
import socket
import tempfile
import threading
import time
import uuid

import acceptance
import changes
import mergekit
import transport


def _member_results(turn, check):
    """Link to the actual combined check without claiming any separate run."""
    for card in turn.get("blocks", []):
        if card.get("kind") != "subagent" or not card.get("memberID"):
            continue
        state, merged = check["state"], card.get("mergeState")
        if merged in {"conflict", "blocked", "error"} or card["state"] != "ok":
            state, note = "excluded", "未汇入本轮候选，未参与联合验收"
        elif not card.get("changedPaths"):
            state, note = "none", "无文件改动，无需单独验收"
        else:
            note = {
                "running": "联合验收中", "interrupted": "联合验收中断",
                "passed": "联合验收通过", "failed": "联合验收未通过，请查看本轮日志",
                "cancelled": "联合验收已取消", "error": "未能执行联合验收",
            }.get(state, "联合验收结果待确认")
            if check.get("exitCode") is not None:
                note += f"（退出码 {check['exitCode']}）"
        card.update(checkID=check["id"], checkState=state, checkDetail=note)


def command_for(value) -> str:
    if not isinstance(value, str) or not value.strip() or "\x00" in value:
        raise ValueError("请填写要在每份候选副本中运行的验收命令。")
    # Preserve quoting, heredocs and intentional line breaks verbatim.
    return value


def _copy_tree(src: Path, dest: Path):
    def clone(source, output):
        mergekit._copy(Path(source), Path(output), os.lstat(source).st_mode)
        return output

    shutil.copytree(src, dest, symlinks=True, copy_function=clone)


def _check_baseline(folder, turn):
    meta = mergekit._load(folder / "contest.json")
    if not meta or not (folder / "base").is_dir():
        raise ValueError("本组起始快照不完整，请另开一次竞赛。")
    if (
        meta["project"] != turn["project"]
        or meta["command"] != turn["verificationCommand"]
    ):
        raise ValueError("同一组竞赛必须使用同一个项目和同一条验收命令。")
    if turn.get("teamSnapshot") and meta["digest"] != turn["teamSnapshot"]:
        raise ValueError("本组起始快照编号与候选记录不符。")
    return meta


def _restore_files(stage: Path, work: Path, *, original: Path | None = None):
    """Overlay the exact Git blobs we will offer for merge, even after compact().

    If continuing an unpublished change, reconstruct BOTH sides of its diff.
    A concurrent edit in the user's project must not become the old side of
    that diff, or a later three-way merge would overwrite it silently.
    """
    with mergekit._storage(stage / "integration") as (store, repo):
        data = mergekit._load(store / "preview.json")
        if not data or data.get("invalid"):
            raise ValueError("候选改动尚未完整保存，暂时无法重建。")
        before, after = (
            mergekit._entries(store, repo, data[role]) for role in ("old", "new")
        )
        for role, ref in (("old", "base"), ("new", "result")):
            tree = (
                mergekit._git(
                    store, "rev-parse", "--verify", f"refs/minicode/{ref}", repo=repo
                )
                .stdout.decode()
                .strip()
            )
            if tree != data[role]:
                raise ValueError("候选文件与已保存的修改记录不符。")
        # Remove only touched files from the private copy, keeping unrelated
        # additions. This also handles a file being replaced by a directory.
        touched = before.keys() | after.keys()
        for name in sorted(touched, key=lambda n: n.count("/")):
            path = work / name
            if not mergekit._safe_parent(work, name):
                raise ValueError(f"无法重建候选中的路径：{name}")
            if path.is_symlink() or path.is_file():
                path.unlink()
        for name in sorted(touched, key=lambda n: n.count("/"), reverse=True):
            path = work / name
            parent = path.parent
            while parent != work:
                try:
                    parent.rmdir()
                except OSError:
                    break
                parent = parent.parent

        def checkout(target, which, entries):
            for name in entries:
                path = target / name
                if not mergekit._safe_parent(target, name):
                    raise ValueError(f"无法写入候选中的路径：{name}")
                if path.exists():
                    path.rmdir()  # Never erase unrelated new children.
            mergekit._git(target, "read-tree", data[which], repo=repo)
            mergekit._git(target, "checkout-index", "--all", repo=repo)
            if any(not mergekit._safe_file(target, name) for name in entries):
                raise ValueError("候选包含无法在独立副本中还原的文件。")

        if original is not None:
            _copy_tree(work, original)
            checkout(original, "old", before)
        checkout(work, "new", after)


def revision_source(turn, turns):
    """Resolve an immutable delivery, never a session's latest candidate."""
    source = turns.get(turn["revisionOf"])
    if (not source or not turn.get("groupID")
            or any(source.get(k) != turn.get(k) for k in
                   ("sid", "groupID", "project", "teamFlow", "teamInputs", "verificationCommand"))
            or source.get("phase") != "done"
            or (source.get("responseJID") and source["responseJID"] != turn["jid"])
            or source.get("interrupted") or turn["mode"] == "ask"
            or turn.get("_members") or turn.get("goal")):
        raise ValueError("找不到同一组中指定成员的完整交付，未开始续改。")
    if turn.get("revisionCheck"):
        record = next((v for v in source.get("verifications", [])
                       if v["id"] == turn["revisionCheck"] and v["state"] != "running"), None)
        if not record:
            raise ValueError("这次验收记录已不可用，请重新选择。")
        turn["_revisionCommand"] = command_for(record["command"])
    return source


def prepare_revision(engine, turn, base):
    source = revision_source(turn, engine.turns)
    source_stage = engine.stage(source)
    if source.get("teamFlow") == "competition":
        info = engine.checks.capture(turn, base)
        if source.get("teamSnapshot") != transport._tree_digest(base):
            raise ValueError("候选原始快照已变化，未开始续改。")
    else:
        info = mergekit._load(source_stage / "capture.json")
        saved = source_stage / "revision-base"
        if not info or not saved.is_dir() or saved.is_symlink():
            raise ValueError("这份旧交付缺少完整起始快照，不能以当前磁盘替代。")
        _copy_tree(saved, base)
        if not source.get("teamSnapshot") or source["teamSnapshot"] != transport._tree_digest(base):
            raise ValueError("这份交付的起始快照与历史记录不匹配，未开始续改。")
        mergekit._save(base.parent, "capture.json", info)
    if source["files"]:
        original = base.parent / "original"
        if original.is_dir():
            shutil.rmtree(original)
        _copy_tree(base, original)
        _restore_files(source_stage, base)
    return info


def _verify_merge(stage: Path, turn: dict, work: Path) -> str:
    """Rehearse the normal Apply operation in a disposable tree and journal."""
    from copy import deepcopy

    import workflow

    project = Path(turn["project"]).resolve(strict=True)
    capture = mergekit._load(stage / "capture.json")
    if capture and (
        capture["root"] != str(project) or capture["branch"] != turn["branch"]
    ):
        raise ValueError("这份改动与原项目或分支不一致。")
    batches = deepcopy(turn.get("_batches", {}))
    retry = list(turn.get("_applying", []))
    info = mergekit.capture(project, work)
    if info["branch"] != turn["branch"]:
        raise ValueError(workflow.explain("branch_changed"))
    # A goal may only need to prove the current project already passes.
    # There is no integration batch in that case. Verify the independent
    # snapshot captured above without attempting an empty merge.
    if turn.get("goal") and not turn["files"]:
        return transport._tree_digest(work)
    # Applied batches keep any later local edits. Reverted and unfinished
    # batches are eligible to reapply, just as in the interactive workflow.
    candidate = dict(
        project=str(work),
        branch=mergekit.branch(work),
        files=turn["files"],
        _batches=batches,
        _applying=retry,
    )
    remaining = set(workflow._remaining(candidate))
    # The regular snapshot omits ignored files, empty directories and unsafe
    # links. Apply still sees them when deciding whether a path can be written.
    with mergekit._project_lock(project):
        blocked = mergekit._invalid_local(project, remaining)
        if blocked:
            raise ValueError(
                "本地路径与本轮改动冲突，未运行验收命令。" + "、".join(sorted(blocked))
            )
        touched = {row["path"] for row in candidate["files"]}
        parents = {str(p) for n in remaining for p in Path(n).parents if p.parts}
        listing = {}
        for name in touched | parents:
            source, target = project / name, work / name
            if (
                os.path.lexists(target)
                or not mergekit._safe_file(project, name)
                or not mergekit._exact(project, name, listing)
            ):
                continue
            if not mergekit._safe_parent(work, name):
                raise ValueError(f"验收副本中的路径冲突。{name}")
            before = mergekit._stamp(source)
            target.parent.mkdir(parents=True, exist_ok=True)
            mergekit._copy(source, target, before.mode)
            if not mergekit._still_current(source, target, before):
                raise ValueError(f"准备验收时本地文件有变化。{name}")

    # Never run even read-tree against the original private index. A real
    # apply or undo may still need every journal entry, including pending ones.
    original = stage / "integration"
    if original.is_symlink() or not original.is_dir():
        raise ValueError("无法读取本轮改动记录。")
    with tempfile.TemporaryDirectory(prefix="Liny-Merge-") as directory:
        trial = Path(directory)
        store = trial / "integration"
        with mergekit._lock(original, exclusive=False):
            _copy_tree(original, store)
        if (
            turn.get("_localCommand")
            or batches != turn.get("_batches", {})
            or retry != turn.get("_applying", [])
        ):
            raise ValueError("准备验收时本轮合并状态有变化，请重新验收。")
        preview = mergekit._load(store / "preview.json")
        if not preview or preview.get("invalid"):
            raise ValueError("本轮改动尚未完整保存，暂时无法验收。")
        refs = (
            mergekit._git(
                store,
                "rev-parse",
                "refs/minicode/base",
                "refs/minicode/result",
                repo=store / "isolated.git",
            )
            .stdout.decode()
            .splitlines()
        )
        if refs != [preview["old"], preview["new"]]:
            raise ValueError("本轮改动与保存的版本不符。")
        for path in (store / "batches").glob("*/*.json"):
            if path.name in {"state.json", "pending.json"}:
                record = mergekit._load(path)
                if record["root"] != str(project):
                    raise ValueError("合并记录属于其他项目。")
                mergekit._save(
                    path.parent, path.name, dict(record, root=str(work.resolve()))
                )
        workflow.apply_changes(trial, candidate, lambda: None)
        if candidate["conflicts"] or candidate["mergeError"]:
            paths = "、".join(candidate["conflicts"])
            raise ValueError(
                f"合并演练发生冲突，未运行验收命令。{candidate['mergeError']} {paths}".rstrip()
            )
    return transport._tree_digest(work)


class Checks:
    def __init__(self, engine):
        self.engine = engine
        self.condition = engine.team_changed
        self.running: dict[str, tuple[str, threading.Event]] = {}

    def _folder(self, turn):
        return self.engine.root / "Contests" / turn["groupID"]

    def retire_unused(self, deleted):
        """Detach the shared copy only after the final session leaves the group.

        The caller holds stateLock while deciding membership and renaming. The
        slower recursive removal runs after releasing the lock.
        """
        groups = {t["groupID"] for t in deleted if t.get("teamFlow") == "competition"}
        if not groups:
            return []
        groups.difference_update(t.get("groupID") for t in self.engine.turns.values())
        root = self.engine.root / "Contests"
        removed = []
        for group in groups:
            folder = root / group
            if not folder.exists() or root.is_symlink() or folder.is_symlink():
                continue
            removed.append(folder.rename(root / (".deleting-" + uuid.uuid4().hex)))
        return removed

    def capture(self, turn, base):
        """Publish one immutable baseline atomically, even with concurrent members."""
        group = self._folder(turn)
        group.mkdir(mode=0o700, parents=True, exist_ok=True)
        saved = group / "snapshot"
        with mergekit._lock(group):
            # A late candidate has no teamSnapshot yet. Compare the saved copy
            # to its siblings, even if both the manifest and tree were replaced.
            with self.engine.stateLock:
                known = {
                    t["teamSnapshot"] for t in self.engine.turns.values()
                    if t.get("groupID") == turn["groupID"] and t.get("teamSnapshot")
                }
            if not saved.exists():
                if known:
                    raise ValueError("本组的原始快照已经丢失，无法按原起点重跑。")
                with tempfile.TemporaryDirectory(dir=group) as scratch:
                    tmp = Path(scratch)
                    info = changes.capture(Path(turn["project"]), tmp / "base")
                    meta = dict(
                        project=turn["project"],
                        command=turn["verificationCommand"],
                        digest=transport._tree_digest(tmp / "base"),
                        info=info,
                    )
                    mergekit._save(tmp, "contest.json", meta)
                    tmp.rename(saved)
            meta = _check_baseline(saved, turn)
            if known and known != {meta["digest"]}:
                raise ValueError("竞赛的起始快照与已提交的候选不一致。")
        _copy_tree(saved / "base", base)
        if transport._tree_digest(base) != meta["digest"]:
            raise ValueError("竞赛的原始快照发生变化，未使用其他版本替换。")
        info = meta["info"]
        mergekit._save(base.parent, "capture.json", dict(info, root=turn["project"]))
        return info

    def materialize(self, turn, work):
        stage = self.engine.stage(turn)
        if turn.get("teamFlow") == "competition":
            saved = self._folder(turn) / "snapshot"
            meta = _check_baseline(saved, turn)
            _copy_tree(saved / "base", work)
            if transport._tree_digest(work) != meta["digest"]:
                raise ValueError("已保存的竞赛起点发生变化，无法重建原候选。")
        elif turn.get("revisionOf"):
            _copy_tree(stage / "revision-base", work)
            if transport._tree_digest(work) != turn["teamSnapshot"]:
                raise ValueError("续改起点已变化，请核对历史版本。")
            if turn["files"]:
                _restore_files(stage, work)
            return transport._tree_digest(work)
        else:
            return _verify_merge(stage, turn, work)
        if not turn["files"]:
            return meta["digest"]  # Already verified above, no overlay to hash again.
        _restore_files(stage, work)
        return transport._tree_digest(work)

    def restore(self, turn):
        rows = turn.get("verifications", [])
        valid = []
        for check in rows if isinstance(rows, list) else []:
            if (
                isinstance(check, dict)
                and all(
                    isinstance(check.get(k), str)
                    for k in ("id", "command", "state", "source", "host", "output")
                )
                and all(
                    type(check.get(k)) in (int, float) for k in ("started", "ended")
                )
                and (
                    check.get("exitCode") is None
                    or (
                        isinstance(check["exitCode"], int)
                        and not isinstance(check["exitCode"], bool)
                    )
                )
            ):
                valid.append(check)
        if valid != rows:
            # Keep the conversation and the original on disk. Do not accidentally
            # treat an older green result as the last check after a corrupt write.
            valid.append(
                dict(
                    id=uuid.uuid4().hex,
                    command="",
                    state="error",
                    source="",
                    host="",
                    started=0,
                    ended=0,
                    exitCode=None,
                    output="有验收记录损坏，请重新验收。",
                )
            )
            turn["verifications"] = valid
        changed = False
        for check in valid:
            if check["state"] == "passed" and (
                type(check.get("exitCode")) is not int or check["exitCode"] != 0
            ):
                check["state"] = "error"
                changed = True
            if check["state"] == "running":
                # Restart time includes app downtime. The log is a lower
                # bound on progress, not evidence of a successful process exit.
                ended, output = check["started"], check["output"]
                if re.fullmatch("[0-9a-f]{32}", check["id"]):
                    log = self.engine.stage(turn) / "checks" / check["id"] / "output.log"
                    with contextlib.suppress(OSError), log.open("rb") as stream:
                        last = os.fstat(stream.fileno()).st_mtime
                        ended = max(ended, min(last, time.time()))
                        output = acceptance._tail(stream.fileno()) or output
                check.pop("commandSeconds", None)
                check.update(
                    state="interrupted",
                    ended=ended,
                    exitCode=None,
                    output=output + "\n验收中断，完整耗时未知。可重新验收，模型无需重跑。",
                )
                changed = True
        if changed:
            _member_results(turn, valid[-1])
            self.engine.save(turn, False)

    def start(self, turn, command, *, automatic=False, workflow=None):
        # The initial run uses the group's exact script. Explicit rechecks
        # may use a different script, which remains visible in their history.
        if automatic and turn.get("teamFlow") == "competition":
            command = turn.get("_revisionCommand", turn["verificationCommand"])
        command = command_for(command)
        jid = turn["jid"]
        with self.condition:
            if workflow:
                # The check itself is the receipt. Persist it before launching
                # the command and reuse it even after interruption or failure.
                for prior in turn.get("verifications", []):
                    if prior.get("requestID") == workflow["requestID"]:
                        if prior["command"] != command or any(prior.get(k) != v for k, v in workflow.items()):
                            raise ValueError("该请求已用于另一项工作流，请重新发起。")
                        if not automatic:
                            self.engine.push(turn)
                        return
            if jid in self.running:
                raise ValueError("这份候选正在验收，结果会在这里更新。")
            allow_empty = not workflow and (turn.get("goal") or turn.get("teamFlow") == "competition")
            if not automatic and (turn["phase"] != "done" or (not turn["files"] and not allow_empty)):
                raise ValueError("请先取得这份候选的完整改动。")
            if (
                self.engine.close.is_set()
                or turn["sid"] in self.engine.deleted_sessions
            ):
                return
            check = dict(
                id=uuid.uuid4().hex,
                command=command,
                state="running",
                source="",
                host=socket.gethostname(),
                output="",
                exitCode=None,
                started=time.time(),
                ended=0,
                **(workflow or {}),
            )
            stop = threading.Event()
            self.running[jid] = (check["id"], stop)
            prior = dict(turn)
            try:
                fields = {"verifications": [*turn.get("verifications", []), check]}
                if any(b.get("memberID") for b in turn.get("blocks", [])):
                    turn["blocks"] = [dict(b) for b in turn["blocks"]]
                    _member_results(turn, check)
                # A project check is one step of the pending merge. Returning
                # to merge after restart drains the rest of its saved plan.
                if automatic and not workflow:
                    fields["_step"] = "verify"
                    if turn.get("goal"):
                        fields["_goalCheckID"] = check["id"]
                self.engine.update(turn, "verify" if automatic else None, **fields)
            except Exception:
                turn.clear()
                turn.update(prior)
                self.running.pop(jid, None)
                self.condition.notify_all()
                raise
        if automatic:
            self._run(turn, check, stop)
        else:
            try:
                self.engine.background(self._run, turn, check, stop)
            except Exception as exc:
                with self.condition:
                    self.running.pop(jid, None)
                    self.condition.notify_all()
                    check.update(
                        state="error", ended=time.time(), output=f"未能启动验收：{exc}"
                    )
                    _member_results(turn, check)
                    self.engine.save(turn)

    def _run(self, turn, check, stop):
        log = self.engine.stage(turn) / "checks" / check["id"] / "output.log"

        def cancelled():
            return stop.is_set() or self.engine.close.is_set()

        def progress(output):
            with self.condition:
                check["output"] = output
                self.engine.push(turn)

        # Save the terminal result before cleaning the disposable tree. A
        # late stop or cleanup failure must not erase an observed exit code.
        with contextlib.ExitStack() as cleanup:
            began = None
            try:
                folder = cleanup.enter_context(
                    tempfile.TemporaryDirectory(prefix="Liny-Candidate-", ignore_cleanup_errors=True)
                )
                work = Path(folder) / (Path(turn["project"]).name or "Project")
                source = self.materialize(turn, work)
                with self.condition:
                    check["source"] = source
                    if turn.get("teamFlow") == "competition" and turn.get("teamSnapshot"):
                        check["teamSnapshot"] = turn["teamSnapshot"]
                    self.engine.save(turn)
                began = time.monotonic()
                result = acceptance.run(
                    work, check["command"], log, cancelled, progress
                )
            except Exception as exc:
                result = dict(state="error", exitCode=None, output=f"未能完成验收：{exc}")
            finally:
                ended = time.time()
                elapsed = time.monotonic() - began if began is not None else None
                with self.condition:
                    self.running.pop(turn["jid"], None)
                    self.condition.notify_all()
                    if elapsed is not None:
                        check["commandSeconds"] = elapsed
                    if result["exitCode"] is None:
                        output = result["output"] or check["output"]
                        if self.engine.close.is_set():
                            result.update(
                                state="interrupted", output=output + "\n验收中断，可重新验收。"
                            )
                        elif stop.is_set() and result["state"] != "cancelled":
                            result.update(state="cancelled", output=output + "\n命令已取消。")
                    check.update(result, ended=ended)
                    _member_results(turn, check)
                    if turn.get("goal") and turn["phase"] == "done":
                        import goals

                        goals.refresh_completed(turn)
                    if not log.exists():
                        with contextlib.suppress(OSError):
                            log.parent.mkdir(parents=True, exist_ok=True)
                            log.write_text(check["output"], encoding="utf-8")
                    self.engine.save(turn)

    def cancel(self, turn, check_id):
        with self.condition:
            entry = self.running.get(turn["jid"])
            if entry and entry[0] == check_id:
                entry[1].set()

    def shutdown(self):
        with self.condition:
            for _, stop in self.running.values():
                stop.set()
            self.condition.wait_for(lambda: not self.running)
