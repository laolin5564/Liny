#!/usr/bin/env python3
"""Explicit live Liny acceptance. Never selected by unittest discovery."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import queue
import re
import secrets
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import zlib
from pathlib import Path

BACKEND = Path(__file__).resolve().parents[1] / "Backend"
FABLE = "claude-fable-5-2"
SONNET = "claude-sonnet-5-6"
FINAL = {"done", "cancelled", "error"}
LOCAL = b"independent local edit\n"
ORIGINAL = b"old color\n"


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, flush=True)


def uid():
    return uuid.uuid4().hex


def add_claude_target(parser):
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--claude-host",
        default=os.getenv("LINY_CLAUDE_HOST"),
        help="SSH 别名或 用户名@主机",
    )
    group.add_argument(
        "--claude-local",
        action="store_const",
        dest="claude_host",
        const="",
        help="使用本机 Claude Code",
    )


def selected_claude(parser, args):
    if args.claude_host is None:
        parser.error("请选用 --claude-local、--claude-host 或环境变量 LINY_CLAUDE_HOST")
    sys.path.insert(0, str(BACKEND))
    from transport import for_target

    try:
        return for_target(args.claude_host)
    except ValueError as exc:
        parser.error(str(exc))


def fixture(project, image):
    """Build a fresh, staged but uncommitted repo and the two-color test image."""
    project.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(
        GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_OPTIONAL_LOCKS="0"
    )

    def git(*args):
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", *args],
            cwd=project,
            env=env,
            check=True,
        )

    git("init", "--template=", "-q", "-b", "main")
    (project / "target.txt").write_bytes(ORIGINAL)
    (project / "local.txt").write_bytes(b"baseline\n")
    git("add", "--", "target.txt", "local.txt")

    # RGB test fixture, green left and red right, 460 by 240. No Pillow dependency.
    def chunk(tag, data):
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data))
        )

    header = struct.pack(">IIBBBBB", 460, 240, 8, 2, 0, 0, 0)
    row = b"\0" + b"\x00\xc0\x00" * 230 + b"\xee\x00\x00" * 230
    image.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(row * 240))
        + chunk(b"IEND", b"")
    )
    return (project / ".git/index").read_bytes()


def plan(project, image, nonce):
    editor = uid()

    def request(sid, model, prompt, mode="ask", attachments=None):
        return {
            "op": "send",
            "jid": uid(),
            "sid": sid,
            "project": str(project),
            "model": model,
            "effort": "medium",
            "mode": mode,
            "auto": True,
            "prompt": prompt,
            "attachments": attachments or [],
        }

    edit = request(
        editor,
        FABLE,
        f"这是独立的验收测试。记住标记 {nonce}，不要将标记写入文件。用 Read 读取 target.txt，"
        "将第一行改为 warm，保留末尾换行，其他文件保持原样。完成后只回复完成。",
        "edit",
    )
    colors = request(
        uid(),
        SONNET,
        "图中左侧和右侧分别是什么颜色？按顺序仅用中文两个颜色词回答，不使用任何工具。",
        attachments=[
            {"id": uid(), "kind": "image", "path": str(image), "name": image.name}
        ],
    )
    resume = request(
        editor,
        FABLE,
        "我上一轮要求你记住的标记是什么？只输出原始标记，不使用工具，不读取文件。",
    )
    return edit, colors, resume


class Engine:
    """Each process gets its own event queue. Old events cannot satisfy restart checks."""

    def __init__(self, cmd, store, report, timeout, *, claude=None):
        self.cmd = cmd
        self.target = (
            claude.target if claude is not None else os.getenv("LINY_CLAUDE_HOST")
        )
        self.store = store
        self.summary = report["turns"]
        self.timeout = timeout
        self.queue = queue.Queue()
        self.turns = {}
        self.last = {}

    def __enter__(self):
        configure = self.target is not None and "--managed" not in self.cmd
        flags = ["--managed"] if configure else []
        self.process = subprocess.Popen(
            [*self.cmd, *flags, "--store", str(self.store)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )

        def reader():
            try:
                for line in self.process.stdout:
                    self.queue.put(json.loads(line))
            except (ValueError, OSError) as exc:
                self.queue.put({"kind": "problem", "message": str(exc)})
            finally:
                self.queue.put(None)

        self.thread = threading.Thread(target=reader, daemon=True)
        self.thread.start()
        if configure:
            self.send(op="configureAgents", enabled=["claude", "codex", "agy", "grok"])
        return self

    def __exit__(self, exc_type, exc, tb):
        try:
            if self.process.poll() is None:
                self.send(op="quit")
                self.process.wait(timeout=15)
        finally:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
            self.process.stdin.close()
            self.thread.join(timeout=1)
            self.process.stdout.close()
        if exc_type is None:
            require(
                self.process.returncode == 0, f"引擎退出码为 {self.process.returncode}"
            )

    def send(self, **item):
        if item.get("op") == "configureAgents" and self.target is not None:
            item.setdefault("claudeTarget", self.target)
        self.process.stdin.write(json.dumps(item, ensure_ascii=False) + "\n")
        self.process.stdin.flush()

    def wait(self, label, predicate):
        end = time.monotonic() + self.timeout
        while True:
            try:
                event = self.queue.get(timeout=max(0, end - time.monotonic()))
            except queue.Empty:
                raise TimeoutError(f"等待「{label}」超时") from None
            require(event is not None, f"等待「{label}」时引擎意外退出")
            kind = event["kind"]
            if kind == "problem":
                raise RuntimeError(event.get("message", "引擎未能处理请求"))
            if kind == "turn":
                t = event["turn"]
                jid = t["jid"]
                self.turns[jid] = t
                summary = self.summary[jid]
                summary.update(
                    {
                        k: t.get(k)
                        for k in (
                            "phase",
                            "merge",
                            "native",
                            "liveModel",
                            "duration",
                            "accepted",
                        )
                    }
                )
                key = (t["phase"], t["merge"], t["liveModel"])
                if self.last.get(jid) != key:
                    log(
                        summary["label"],
                        t["phase"],
                        t["merge"],
                        "实际模型",
                        t["liveModel"] or "等待返回",
                    )
                    self.last[jid] = key
                if t["phase"] in {"error", "cancelled"} or t.get("mergeError"):
                    raise RuntimeError(
                        summary["label"]
                        + " "
                        + (t.get("error") or t.get("mergeError") or t["phase"])
                    )
            if predicate(event):
                return event

    def ready(self):
        self.wait("引擎启动", lambda e: e["kind"] == "ready")

    def finished(self, msg):
        jid = msg["jid"]
        if self.turns.get(jid, {}).get("phase") not in FINAL:
            self.wait(
                "任务完成", lambda _: self.turns.get(jid, {}).get("phase") in FINAL
            )
        t = self.turns[jid]
        require(t["phase"] == "done" and t["sid"] == msg["sid"], "会话或任务终态异常")
        require(t["native"] == str(uuid.UUID(hex=msg["sid"])), "原生会话编号与请求不符")
        require(
            t["liveModel"] == msg["model"],
            f"指定 {msg['model']}，实际返回 {t['liveModel']}",
        )
        return t

    def change(self, jid, operation, expected):
        self.send(op=operation, jid=jid)

        def action(name):
            return lambda e: (
                e["kind"] == "local" and e["jid"] == jid and e["action"] == name
            )

        self.wait(operation + " 开始", action(operation))
        self.wait(operation + " 结束", action(""))
        require(self.turns[jid]["merge"] == expected, f"{operation} 结束后合并状态不符")


def text(turn):
    return "\n".join(b["body"] for b in turn["blocks"] if b["kind"] == "text").strip()


def check_files(project, index, target, local):
    require((project / ".git/index").read_bytes() == index, "Git 暂存区发生变化")
    require((project / "target.txt").read_bytes() == target, "目标文件内容不正确")
    require((project / "local.txt").read_bytes() == local, "独立的本机编辑未保留")
    require(
        {p.name for p in project.iterdir()} == {".git", "local.txt", "target.txt"},
        "示例工程出现额外文件",
    )


def cleanup(project, requests, transport):
    """Only the three generated jobs and this private temp project's two-file basis."""
    for msg in requests:
        transport.cleanup(msg["jid"])
    key = hashlib.sha256(os.fsencode(project)).hexdigest()[:32]
    # No caller-supplied paths on the host. Verify both exact files under the
    # project lock and remove them by name. Never touch Claude session storage.
    program = r"""
use strict;
use warnings;
use Fcntl qw(:flock);
use Digest::SHA;
my ($key,@digests)=@ARGV;
die unless $key =~ /\A[0-9a-f]{32}\z/ && @digests==2;
my $dir="$ENV{HOME}/.local/share/minicode/v1/bases/$key";
exit 0 if !-e $dir;
die if -l $dir || -l "$dir/lock";
open my $lock,'>>',"$dir/lock" or die;
flock($lock,LOCK_EX) or die;
my $tree="$dir/tree";
exit 0 if !-e $tree;
die unless -d $tree && !-l $tree;
opendir my $d,$tree or die;
my @names=sort grep {$_ ne '.' && $_ ne '..'} readdir($d);
closedir $d;
die unless @names==2 && $names[0] eq "local.txt" && $names[1] eq "target.txt";
for my $file (@names) {
    my $path="$tree/$file";
    die if !-f $path || -l $path;
    open my $fh,'<',$path or die;
    binmode $fh;
    die unless Digest::SHA->new(256)->addfile($fh)->hexdigest eq shift @digests;
}
unlink("$tree/local.txt","$tree/target.txt")==2 or die;
rmdir $tree or die;
unlink "$dir/lock" or die;
rmdir $dir or die;
"""
    digests = [
        hashlib.sha256((project / name).read_bytes()).hexdigest()
        for name in ("local.txt", "target.txt")
    ]
    transport._ssh(
        "/usr/bin/perl - " + " ".join([key, *digests]), program.encode(), timeout=30
    )


def accept(cmd, store, project, index, requests, nonce, report, timeout, claude):
    edit, colors, resume = requests
    first_ids = (edit["jid"], colors["jid"])
    with Engine(cmd, store, report, timeout, claude=claude) as engine:
        engine.ready()
        engine.send(op="doctor")
        device = engine.wait("桌面认证", lambda e: e["kind"] == "device")["device"]
        report["device"] = device
        require(device["online"] and device["auth"], device["message"])
        log(device["message"], device["version"])
        engine.send(**edit)
        engine.send(**colors)
        engine.wait(
            "双会话送达",
            lambda _: all(engine.turns.get(j, {}).get("accepted") for j in first_ids),
        )
        accepted = {j: engine.turns[j]["accepted"] for j in first_ids}
        require(
            all(engine.turns[j]["phase"] == "run" for j in first_ids),
            "两条会话未同时进入执行阶段",
        )
    log("双会话均已送达。已退出本机引擎，5 秒后重新连接。")
    check_files(project, index, ORIGINAL, b"baseline\n")
    (project / "local.txt").write_bytes(LOCAL)
    report["checks"].append("parallel-disconnect")
    time.sleep(5)
    with Engine(cmd, store, report, timeout, claude=claude) as engine:
        engine.ready()
        require(
            all(engine.turns[j]["accepted"] == accepted[j] for j in first_ids),
            "原任务未正确恢复",
        )
        a = engine.finished(edit)
        b = engine.finished(colors)
        require(
            a["merge"] == "applied" and a["written"] == ["target.txt"],
            "未按预期合并目标文件",
        )
        require(
            any(
                x["kind"] == "tool"
                and x["name"] in {"Write", "Edit", "MultiEdit"}
                and x["state"] == "ok"
                for x in a["blocks"]
            ),
            "缺少实际编辑活动",
        )
        check_files(project, index, b"warm\n", LOCAL)
        report["checks"].append("restored-merge-and-index")
        require(a["native"] != b["native"], "两条并行会话未隔离")
        require(re.findall("[绿红]", text(b)) == ["绿", "红"], "识图结果顺序不正确")
        require(
            not b["written"] and not any(x["kind"] == "tool" for x in b["blocks"]),
            "识图会话发生意外工具调用",
        )
        report["checks"].append("image-left-green-right-red")
        engine.send(op="diff", jid=edit["jid"], path="target.txt")
        patch = engine.wait(
            "查看差异",
            lambda e: (
                e["kind"] == "diff"
                and e["jid"] == edit["jid"]
                and e["path"] == "target.txt"
            ),
        )
        lines = patch["text"].splitlines()
        require("-old color" in lines and "+warm" in lines, "返回的差异不完整")
        report["checks"].append("diff")
        engine.send(**resume)
        c = engine.finished(resume)
        require(
            c["native"] == a["native"] and text(c) == nonce,
            "原生会话没有正确记住随机标记",
        )
        require(
            not any(x["kind"] == "tool" for x in c["blocks"]), "续聊时意外读取了文件"
        )
        report["checks"].append("native-resume")
        engine.change(edit["jid"], "undo", "reverted")
        check_files(project, index, ORIGINAL, LOCAL)
        report["checks"].append("undo-and-index")
        engine.change(edit["jid"], "apply", "applied")
        check_files(project, index, b"warm\n", LOCAL)
        report["checks"].append("redo-and-index")
    cleanup(project, requests, claude)
    report["checks"].append("remote-fixture-cleanup")


def main():
    parser = argparse.ArgumentParser(
        description="Liny 现场验收。默认以合成项目和图片发起三次真实 Claude 请求。"
    )
    add_claude_target(parser)
    parser.add_argument(
        "--engine",
        type=Path,
        metavar="ABSOLUTE_PATH",
        help="打包 MiniEngine 的绝对路径，省略时使用源码引擎",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="仅检查合成项目、图片和请求格式，不启动引擎或连接 Claude",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=380,
        metavar="SECONDS",
        help="每个验收阶段的等待秒数，默认 380",
    )
    args = parser.parse_args()
    claude = None if args.dry_run else selected_claude(parser, args)
    if args.engine and not (
        args.engine.is_absolute()
        and args.engine.is_file()
        and os.access(args.engine, os.X_OK)
    ):
        parser.error("--engine 必须指向可执行的 MiniEngine 绝对路径")
    if args.timeout < 1:
        parser.error("--timeout 需要正整数")
    sys.path.insert(0, str(BACKEND))
    sys.dont_write_bytecode = True
    os.umask(0o077)
    folder = Path(tempfile.mkdtemp(prefix="minicode-accept-")).resolve()
    store = folder / "store"
    project = folder / "示例 项目"
    image = folder / "test.png"
    cmd = (
        [str(args.engine)]
        if args.engine
        else [sys.executable, "-B", "-u", str(BACKEND / "engine.py")]
    )
    nonce = "MC" + secrets.token_hex(6)
    requests = plan(project, image, nonce)
    report = {
        "dryRun": args.dry_run,
        "engine": cmd,
        "checks": [],
        "turns": {},
        "status": "running",
    }
    log("本次验收目录", folder)
    for label, msg in zip(("编辑", "识图", "续聊"), requests, strict=True):
        report["turns"][msg["jid"]] = {
            "label": label,
            "sid": msg["sid"],
            "requested": msg["model"],
        }
        log(label, msg["jid"], "指定模型", msg["model"])
    status = 0
    try:
        index = fixture(project, image)
        check_files(project, index, ORIGINAL, b"baseline\n")
        report["indexSHA256"] = hashlib.sha256(index).hexdigest()
        report["checks"].append("staged-fixture")
        if args.dry_run:
            import engine
            import frames
            import transport

            for msg in requests:
                turn = engine.new_turn(msg, store)
                transport._payload(msg["sid"], frames.user_frame(turn), msg)
            report["checks"].append("message-format")
            report["status"] = "dry-run"
            log("DRY-RUN 本地夹具和消息格式通过。未启动引擎或连接 Claude。")
        else:
            accept(
                cmd,
                store,
                project,
                index,
                requests,
                nonce,
                report,
                args.timeout,
                claude,
            )
            report["status"] = "passed"
            log("PASS 现场验收通过，已回收本次测试文件。")
    except (Exception, KeyboardInterrupt) as exc:  # noqa: BLE001 - always emit a failed live report
        status = 1
        report["status"] = "failed"
        report["error"] = str(exc) or type(exc).__name__
        log("FAIL", report["error"])
    finally:
        receipt = folder / "report.json"
        receipt.write_text(
            json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
        log("验收记录", receipt)
    return status


if __name__ == "__main__":
    sys.exit(main())
