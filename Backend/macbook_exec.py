"""A Mac command belongs to one Liny Claude turn, never to a global server."""

from __future__ import annotations

import os
import signal
import subprocess
import tempfile
import threading
from contextlib import suppress
from pathlib import Path

import macbook_inputs

TOOL = {
    "name": "macbook_exec",
    "description": (
        "Run a zsh command on the user's Mac. Prefer this for builds, tests, "
        "Xcode, Go, npm and Docker. Default snapshot pulls your current workspace files "
        "including unmerged edits, plus local dependencies and env files. Each call "
        "uses a new temporary copy without .git; chain dependent steps with &&. "
        "Use target=project for Git, persistent outputs or actions on the original "
        "saved Mac project. It lacks your unmerged edits. Project commands "
        "operate directly and are outside Liny merge/undo. Edit sources in the task workspace."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "command": {"type": "string", "description": "Noninteractive zsh command"},
            "cwd": {
                "type": "string",
                "description": "Directory relative to the selected project root",
                "default": ".",
            },
            "target": {
                "type": "string",
                "enum": ["snapshot", "project"],
                "default": "snapshot",
            },
        },
        "required": ["command"],
        "additionalProperties": False,
    },
}


def tool_for(turn):
    if not turn.get("_parent"):
        return TOOL
    schema = TOOL["inputSchema"]
    props = dict(schema["properties"])
    props["target"] = dict(props["target"], enum=["snapshot"])
    return dict(
        TOOL,
        description=TOOL["description"].split("Use target=project")[0]
        + "This task uses its own snapshot. Edit sources in the task workspace.",
        inputSchema=dict(schema, properties=props),
    )


def _response(text, error=True):
    return {"isError": error, "content": [{"type": "text", "text": text}]}


def _environment(cwd):
    env = os.environ.copy()
    paths = [
        str(Path.home() / ".local/bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        *env.get("PATH", os.defpath).split(os.pathsep),
    ]
    env.update(
        PATH=os.pathsep.join(dict.fromkeys(paths)),
        PWD=str(cwd),
        PYINSTALLER_RESET_ENVIRONMENT="1",
    )
    return env


class Executor:
    def __init__(self, transport, turn, stage):
        self.transport = transport
        self.stage = stage
        self.project = Path(turn["project"])
        self.child = bool(turn.get("_parent"))
        self.jid = turn["jid"]
        self.sid = turn["sid"]
        self.lock = threading.Lock()
        self.serial = threading.Lock()
        self.closed = turn["mode"] != "agent"
        self.proc = None

    def close(self):
        # Can race with snapshot transfer, Popen, or a command in communicate().
        with self.lock:
            if self.closed:
                return
            self.closed = True
            proc = self.proc
            if proc is not None:
                with suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=0.5)
                except subprocess.TimeoutExpired:
                    pass
                # The shell can exit before a child holding its output pipes.
                with suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGKILL)

    def _check(self):
        if self.closed or (self.stage / "stop").exists():
            raise RuntimeError("本轮命令已停止。")

    def call(self, name, arguments):
        if name != TOOL["name"] or not isinstance(arguments, dict):
            return _response("无效的 Mac 命令请求。")
        command = arguments.get("command")
        subdir = arguments.get("cwd", ".")
        target = arguments.get("target", "snapshot")
        if (
            not isinstance(command, str)
            or not command.strip()
            or not isinstance(subdir, str)
            or not subdir
            or "\0" in command + subdir
            or Path(subdir).is_absolute()
            or target not in ("snapshot", "project")
            or arguments.keys() - {"command", "cwd", "target"}
        ):
            return _response("请提供命令、相对工作目录和有效的执行位置。")
        with self.serial:
            try:
                self._check()
                if target == "project" and not self.child:
                    return self._run(
                        self.project, subdir, command, "原项目（已保存版本）"
                    )
                with tempfile.TemporaryDirectory(
                    dir=self.stage, prefix="macbook-", ignore_cleanup_errors=True
                ) as folder:
                    root = Path(folder) / "workspace"
                    base = self.stage / "base"
                    sha = self.transport.live_snapshot(self.jid, self.sid, base, root)
                    self._check()
                    macbook_inputs.hydrate(self.project, base, root, check=self._check)
                    return self._run(root, subdir, command, f"本轮副本 · {sha[:12]}")
            except Exception as exc:  # Report failure to the same conversation.
                return _response(f"Mac 执行失败（{target}） · {exc}")

    def _run(self, root, subdir, command, label):
        directory = (root / subdir).resolve(strict=True)
        if not directory.is_relative_to(root.resolve()) or not directory.is_dir():
            return _response("工作目录应位于所选项目内。")
        with self.lock:
            self._check()
            proc = self.proc = subprocess.Popen(
                ["/bin/zsh", "-c", command],
                cwd=directory,
                env=_environment(directory),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        try:
            data, _ = proc.communicate()
        finally:
            with self.lock:
                self.proc = None
                stopped = self.closed or (self.stage / "stop").exists()
        if stopped:
            return _response(
                f"Mac · {label} · {subdir} · 已停止\n"
                + data.decode("utf-8", "replace")
            )
        header = f"Mac · {label} · {subdir} · 退出码 {proc.returncode}"
        return _response(
            header + "\n" + data.decode("utf-8", "replace"), proc.returncode != 0
        )
