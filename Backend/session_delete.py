"""Delete the private local journals for a single, already drained conversation."""

import json
import re
import shutil
from pathlib import Path

import history_store


def purge(root: Path, sid: str, turns) -> None:
    runs = root / "Runs"
    trash = runs / (".deleting-" + sid)
    imported = history_store._file(root, sid)
    if runs.is_symlink() or trash.is_symlink():
        raise ValueError("本地记录目录不可用，未能删除对话。")

    # Each move is atomic. After a crash, restore ignores the nested journals
    # and replaying the same deletion also removes the unfinished directory.
    trash.mkdir(mode=0o700, exist_ok=True)
    for turn in turns:
        if turn["sid"] != sid or not re.fullmatch("[0-9a-f]{32}", turn["jid"]):
            raise ValueError("本地对话记录不匹配。")
        stage = runs / turn["jid"]
        if stage.is_symlink():
            raise ValueError("本地任务目录不可用。")
        if not stage.exists():
            continue
        for rec in [*turn.get("_children", []), *turn.get("_retired", []), turn.get("_planner")]:
            if not rec or not re.fullmatch("[0-9a-f]{32}", rec["jid"]):
                continue
            child = runs / rec["jid"]
            checkpoint = child / "agent.json"
            if child.is_symlink() or checkpoint.is_symlink() or not checkpoint.is_file():
                continue
            data = json.loads(checkpoint.read_bytes())
            if (
                data.get("_parent") == turn["jid"]
                and data.get("jid") == rec["jid"]
                and data.get("sid") == rec["sid"]
                and not (child / "turn.json").exists()
            ):
                child.rename(trash / child.name)
        stage.rename(trash / stage.name)
    imported.unlink(missing_ok=True)
    shutil.rmtree(trash)
