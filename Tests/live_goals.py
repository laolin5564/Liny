#!/usr/bin/env python3
"""Opt-in, signed-engine acceptance. Both directions use real subscriptions."""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
import queue
import re
import secrets
import shlex
import shutil
import sys
import tempfile
import time
from pathlib import Path

from live_acceptance import (
    BACKEND, Engine, ORIGINAL, SONNET, check_files, fixture, log, require, text, uid,
    add_claude_target, selected_claude,
)

LOCAL = b"baseline\n"
OTHER = {"claude": "codex", "codex": "claude"}
PROMPT = (
    "这是隔离的双人样例。引用回复里有唯一一个以 REF 开头的标签。"
    "第一轮成员只把 target.txt 的内容改为该标签，主持人只把 local.txt 改为该标签。"
    "第二轮成员根据上一轮验收输出，把 target.txt 改为 NEXT_TOKEN= 后面的完整新标记，"
    "主持人保留已经正确的 local.txt，不替成员修改文件。每个文件只写对应的一行和末尾换行。"
    "只读写本轮项目副本内的这两份文本，不运行验收命令，不查看测试文件，不联网或委派。"
    "各自只需回复自己负责的文件名和实际保存的标记。"
)
ASSIGNMENT = (
    "只编辑 target.txt。第一轮写入引用回复中的 REF 标签，第二轮写入上一轮验收输出中"
    " NEXT_TOKEN= 后的新标记。只写一行，保留末尾换行。不要修改 local.txt 或执行验收。"
)

# Outside the project, never uploaded. No correction value exists before the
# first actual verification. Only its digest is persisted by this program.
ORACLE = '''from pathlib import Path
import hashlib, secrets, sys

def digest(data):
    return hashlib.sha256(data).hexdigest()

if not Path.cwd().parent.name.startswith("Liny-Candidate-"):
    sys.exit(126)
files = [Path("local.txt"), Path("target.txt")]
ref = "REFERENCE_SHA256"
local, target = [
    digest(p.read_bytes()) if not p.is_symlink() and p.is_file() else "missing"
    for p in files
]
receipt = Path(__file__).with_suffix(".digest")
if not receipt.exists():
    correction = "FIX" + secrets.token_hex(8).upper()
    with receipt.open("x", encoding="ascii") as sink:
        sink.write(digest((correction + "\\n").encode()))
    print("REFERENCE_OK=" + str(int(local == target == ref)))
    print("target.txt NEXT_TOKEN=" + correction)
    sys.exit(23)
if local == ref and target == receipt.read_text(encoding="ascii"):
    print("PASS local.txt target.txt")
    sys.exit(0)
# This two-round fixture has no further challenge. Signal a blocked check
# instead of starting an unbounded series of real subscription requests.
print("Second candidate failed. No further challenge.")
sys.exit(126)
'''


def digest(data):
    return hashlib.sha256(data).hexdigest()


class Turns(dict):
    """Engine.wait sees the automatically generated next JID before we may know it."""

    def __missing__(self, jid):
        self[jid] = {"label": "持续目标续轮"}
        return self[jid]


def message(project, provider, models, prompt, **extra):
    return dict(
        op="send", jid=uid(), sid=uid(), provider=provider, model=models[provider],
        project=str(project), prompt=prompt, auto=False, attachments=[],
        codexAccess="auto", **extra,
    )


def model_check(row, provider, models):
    require(row["provider"] == provider and row.get("liveModel"), "实际模型未确认")
    require(not models[provider] or row["liveModel"] == models[provider], "返回模型与请求不符")
    require(row["phase"] == "done" and row.get("native") and row.get("accepted"), "任务未完成")


def wait_turn(client, jid, sid):
    def done(event):
        row = event.get("turn", {})
        require(not row.get("codexApproval"), "合成任务出现额外授权请求")
        require(row.get("goal", {}).get("round", 0) <= 2, "出现额外的目标轮次")
        return client.turns.get(jid, {}).get("phase") == "done"

    if client.turns.get(jid, {}).get("phase") != "done":
        client.wait("模型任务和验收完成", done)
    turn = client.turns[jid]
    require(turn["sid"] == sid and not turn.get("interrupted"), "会话串线或任务中断")
    return turn


def source(client, project, models, label, sessions):
    msg = message(
        project, "codex", models,
        f"本轮只需原样回复以下标签，不加标点或说明，不使用工具，不读取文件。\n{label}",
        mode="ask", solo=True,
    )
    sessions.add(msg["sid"])
    client.summary[msg["jid"]] = {"label": "引用来源", "sid": msg["sid"]}
    client.send(**msg)
    row = wait_turn(client, msg["jid"], msg["sid"])
    model_check(row, "codex", models)
    require(text(row) == label and not row["files"], "短会话没有原样回复标签")
    require(not any(b["kind"] == "tool" for b in row["blocks"]), "标签会话意外调用了工具")
    return dict(sid=row["sid"], jid=row["jid"], kind="reply", title="独立标签")


def inspect_round(client, turn, host, models, reference, label, msg, number, result):
    import changes

    goal = turn["goal"]
    model_check(turn, host, models)
    require(goal["id"] == msg["jid"] and goal["round"] == number, "目标链编号不符")
    require(goal["state"] == ("retrying" if number == 1 else "passed"), "目标未按预期推进")
    require(not turn["auto"] and not turn["written"] and turn["merge"] == "preview", "提前写回")
    require(sorted(f["path"] for f in turn["files"]) == ["local.txt", "target.txt"], "累计差异不符")
    [ref] = turn["sessionRefs"]
    require(
        all(ref.get(k) == v for k, v in reference.items()) and label in ref["excerpt"]
        and ref["sid"] != turn["sid"],
        "跨会话引用丢失或来源不符",
    )
    [card] = [b for b in turn["blocks"] if b["kind"] == "subagent"]
    require(card["state"] == "ok" and card["provider"] == OTHER[host], "受邀成员未交付")
    require(
        card["changedPaths"] == ["target.txt"] and card["mergeState"] == "merged"
        and card["memberID"] == msg["members"][0]["memberID"],
        "成员修改范围、身份或并入结果不符",
    )
    child_id = card["id"]
    require(re.fullmatch("[0-9a-f]{32}", child_id), "成员任务编号无效")
    stage = client.store / "Runs" / child_id
    child = json.loads((stage / "agent.json").read_bytes())
    model_check(child, OTHER[host], models)
    require(
        child["jid"] == child_id and child["_parent"] == turn["jid"]
        and child["sid"] != turn["sid"] and child["sessionRefs"] == [ref],
        "受邀成员没有收到同一条引用或没有独立会话",
    )
    # Check the member's own diff, not a host claim or a later host repair.
    before = ORIGINAL.decode().strip() if number == 1 else label
    after = label if number == 1 else result["correction"]
    patch = changes.diff(stage, "target.txt")
    lines = patch.splitlines()
    require("-" + before in lines and "+" + after in lines, "成员未在原候选上按反馈修改")
    [check] = turn["verifications"]
    require(check["command"] == msg["goalCommand"] and check["source"], "验收指令或候选缺失")
    result["rounds"].append(dict(
        jid=turn["jid"], round=number, hostModel=turn["liveModel"],
        member=OTHER[host], memberModel=child["liveModel"], memberJID=child_id,
        memberID=card["memberID"], memberMerge=card["mergeState"], memberPatch=patch,
        followUpJID=card.get("followUpJID"), goal=goal["state"], candidate=check["source"],
        verdict=check["state"], exit=check["exitCode"], checkID=check["id"],
        seconds=round(turn["ended"] - turn["started"], 2),
    ))
    return card, check


def exercise(client, project, index, models, host, reference, label, sessions, result):
    script = project.parent / f"check-{host}.py"
    expected = (label + "\n").encode()
    program = ORACLE.replace("REFERENCE_SHA256", digest(expected))
    script.write_text(program, encoding="utf-8")
    msg = message(
        project, host, models, PROMPT, mode="edit", sessionRefs=[reference],
        goalCommand=shlex.join([sys.executable, "-I", "-B", str(script)]),
        members=[dict(
            memberID=uid(), provider=OTHER[host], model=models[OTHER[host]],
            assignment=ASSIGNMENT, writeScopes=["target.txt"], codexAccess="auto",
        )],
    )
    require(label not in json.dumps(msg), "标签被直接带进了目标")
    jid, sid = msg["jid"], msg["sid"]
    sessions.add(sid)
    result.update(host=host, sid=sid, rounds=[])
    client.summary[jid] = {"label": host + " 主持第 1 轮", "sid": sid}
    client.send(**msg)
    prior = wait_turn(client, jid, sid)
    original, failed = inspect_round(client, prior, host, models, reference, label, msg, 1, result)
    require(failed["state"] == "failed" and failed["exitCode"] == 23, "首轮没有触发固定失败")
    match = re.search(r"target\.txt NEXT_TOKEN=(FIX[0-9A-F]{16})\b", failed["output"])
    require(match and "REFERENCE_OK=1" in failed["output"], "首轮未用对引用或缺少修正标记")
    correction = match[1]
    result.update(correction=correction, referenceMatched=True)
    require(correction not in program and correction not in json.dumps(msg), "提前泄露修正值")
    check_files(project, index, ORIGINAL, LOCAL)
    next_id = prior["goal"]["nextJID"]
    client.summary[next_id].update(label=host + " 主持第 2 轮", sid=sid)
    final = wait_turn(client, next_id, sid)
    member, passed = inspect_round(client, final, host, models, reference, label, msg, 2, result)
    require(
        final["goal"]["previousJID"] == jid and final["sessionRefs"] == prior["sessionRefs"]
        and member.get("followUpJID") == original["id"] and member["id"] != original["id"],
        "第二轮未接续上轮目标、成员或引用",
    )
    require(
        passed["state"] == "passed" and passed["exitCode"] == 0
        and "PASS local.txt target.txt" in passed["output"] and passed["source"] != failed["source"]
        and script.read_text(encoding="utf-8") == program,
        "修正候选没有在原验收标准下通过",
    )
    check_files(project, index, ORIGINAL, LOCAL)
    client.change(next_id, "apply", "applied")
    try:
        check_files(project, index, (correction + "\n").encode(), expected)
        result["applied"] = True
    finally:
        client.change(next_id, "undo", "reverted")
    check_files(project, index, ORIGINAL, LOCAL)
    result["restored"] = True
    log(host, "跨会话引用、两轮验收、手动写回和逐字撤销通过")


def jobs(store, project, sessions):
    """Collect trusted dispatch IDs before retiring only this test's sessions."""
    result = {}
    for path in (store / "Runs").glob("*/turn.json"):
        if path.is_symlink() or path.parent.is_symlink():
            continue
        row = json.loads(path.read_bytes())
        if row["sid"] not in sessions or row["project"] != str(project):
            continue
        if row.get("_attempted") and row["jid"] == path.parent.name:
            result[row["jid"]] = row["provider"]
        for rec in row.get("_children", []):
            if re.fullmatch("[0-9a-f]{32}", rec["jid"]):
                result[rec["jid"]] = rec["member"]["provider"]
    return result


def retire(client, sessions):
    # deleteSession cancels both the current host and any member or followup
    # still running. A cancelled event during teardown is expected here.
    pending = set(sessions)
    for sid in pending:
        client.send(op="deleteSession", sid=sid)
    end = time.monotonic() + min(client.timeout, 45)
    while pending:
        try:
            event = client.queue.get(timeout=max(0, end - time.monotonic()))
        except queue.Empty:
            raise TimeoutError("等待独立任务清理超时") from None
        require(event is not None, "清理时引擎提前退出")
        if event.get("kind") == "sessionDeleted":
            pending.discard(event.get("ticket"))


def cleanup_basis(project, report, transport):
    """Like live_acceptance.cleanup, but the last upload may be a prior candidate."""
    key = digest(os.fsencode(project))[:32]
    expected = {digest(ORIGINAL), digest(LOCAL), digest((report["label"] + "\n").encode())}
    for item in report["directions"]:
        if correction := item.get("correction"):
            expected.add(digest((correction + "\n").encode()))
    # Only our random project's two exact names with known synthetic contents.
    # Do not touch worker session IDs, CLI histories, or another project's cache.
    program = r"""
use strict;
use warnings;
use Fcntl qw(:flock);
use Digest::SHA;
my $key = shift;
die unless $key =~ /\A[0-9a-f]{32}\z/;
my %allowed = map { $_ => 1 } @ARGV;
my $dir = "$ENV{HOME}/.local/share/minicode/v1/bases/$key";
exit 0 unless -e $dir;
die if -l $dir || -l "$dir/lock" || -l "$dir/tree";
open my $lock,'>>',"$dir/lock" or die;
flock($lock,LOCK_EX) or die;
my $tree = "$dir/tree";
if (-e $tree) {
    opendir my $d,$tree or die;
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir($d);
    closedir $d;
    die unless @names == 2 && $names[0] eq "local.txt" && $names[1] eq "target.txt";
    for my $file (@names) {
        my $path = "$tree/$file";
        die if -l $path || !-f $path;
        open my $in,'<',$path or die;
        binmode $in;
        my $sum = Digest::SHA->new(256)->addfile($in)->hexdigest;
        die unless $allowed{$sum};
    }
    unlink("$tree/local.txt","$tree/target.txt") == 2 or die;
    rmdir $tree or die;
}
unlink "$dir/lock" or die;
rmdir $dir or die;
"""
    transport._ssh(
        "/usr/bin/perl - " + " ".join([key, *sorted(expected)]), program.encode(), timeout=30
    )


def cleanup(store, project, dispatched, report, transport):
    """The engine may have exited before scheduled worker cleanup finished."""
    import localrun

    local = localrun.LocalRunner(store)
    failures = report["cleanupErrors"]
    for jid, provider in dispatched.items():
        try:
            require(re.fullmatch("[0-9a-f]{32}", jid), "任务编号错误")
            runner = transport if provider == "claude" else local
            try:
                runner.cleanup(jid)
            except RuntimeError:
                runner.cancel(jid)
                end = time.monotonic() + 10
                while True:
                    try:
                        runner.cleanup(jid)
                        break
                    except RuntimeError:
                        if time.monotonic() >= end:
                            raise
                        time.sleep(0.25)
        except Exception as exc:
            failures.append(dict(jid=jid, provider=provider, reason=type(exc).__name__))
    if "claude" in dispatched.values():
        try:
            cleanup_basis(project, report, transport)
        except Exception as exc:
            failures.append(dict(stage="claude-basis", reason=type(exc).__name__))


def run(engine, models, hosts, timeout, claude):
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(BACKEND))
    os.umask(0o077)
    root = Path(tempfile.mkdtemp(prefix="Liny-live-goals-", dir="/private/tmp")).resolve()
    work = root / "synthetic"
    work.mkdir()
    store, project = work / "Store", work / "Example"
    receipt = root / "report.json"
    sessions, dispatched = set(), {}
    label = "REF" + secrets.token_hex(7).upper()
    report = dict(
        status="running", models=models, turns=Turns(), directions=[], cleanupErrors=[],
        label=label, hosts=hosts, started=time.time(), timeout=timeout,
    )
    log("双模型持续目标验收记录", receipt)
    try:
        with engine.open("rb") as binary:
            report["engineSHA256"] = hashlib.file_digest(binary, "sha256").hexdigest()
        with contextlib.chdir(work):
            index = fixture(project, work / "unused.png")
            check_files(project, index, ORIGINAL, LOCAL)
            report["indexSHA256"] = digest(index)
            with Engine([str(engine)], store, report, timeout=timeout, claude=claude) as client:
                client.ready()
                client.send(op="configureAgents", enabled=["claude", "codex"])
                try:
                    ref = source(client, project, models, label, sessions)
                    report["source"] = ref
                    for host in hosts:
                        result = {}
                        report["directions"].append(result)
                        exercise(client, project, index, models, host, ref, label, sessions, result)
                finally:
                    try:
                        dispatched.update(jobs(store, project, sessions))
                    finally:
                        try:
                            retire(client, sessions)
                        except Exception as exc:
                            report["cleanupErrors"].append(dict(stage="retire", reason=type(exc).__name__))
        report["status"] = "passed"
    except (Exception, KeyboardInterrupt) as exc:
        report.update(status="failed", error=str(exc)[:500] or type(exc).__name__)
        log("FAIL", report["error"])
    finally:
        try:
            dispatched.update(jobs(store, project, sessions))
            report["jobs"] = dispatched
            cleanup(store, project, dispatched, report, claude)
            if not report["cleanupErrors"]:
                shutil.rmtree(work)
        except Exception as exc:
            report["cleanupErrors"].append(dict(stage="cleanup", reason=type(exc).__name__))
        if report["cleanupErrors"]:
            report["status"] = "failed"
            log("未清理完成，保留本次临时目录和任务编号。")
        report["ended"] = time.time()
        receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        log(report["status"], receipt)
    return int(report["status"] != "passed")


def main():
    parser = argparse.ArgumentParser(
        description="使用已登录的两份订阅实测持续目标。默认一次短问答和两个方向各两轮双人任务。"
    )
    add_claude_target(parser)
    parser.add_argument("engine", nargs="?", type=Path, help="已签名 MiniEngine 路径")
    parser.add_argument("--engine", dest="binary", type=Path, help="已签名 MiniEngine 路径")
    parser.add_argument("--hosts", choices=tuple(OTHER), nargs="+", default=list(OTHER))
    parser.add_argument("--claude-model", default=SONNET)
    parser.add_argument("--codex-model", default="", help="省略时采用本机默认模型")
    parser.add_argument("--timeout", type=int, default=420, help="每阶段最长等待秒数")
    args = parser.parse_args()
    if bool(args.binary) == bool(args.engine):
        parser.error("请用位置参数或 --engine 指定一份 MiniEngine")
    path = (args.binary or args.engine).resolve()
    if not path.is_file() or not os.access(path, os.X_OK):
        parser.error("请指定可执行的 MiniEngine 文件")
    if args.timeout < 1 or len(set(args.hosts)) != len(args.hosts):
        parser.error("超时应为正整数，主持人不能重复")
    models = {"claude": args.claude_model, "codex": args.codex_model}
    return run(path, models, args.hosts, args.timeout, selected_claude(parser, args))


if __name__ == "__main__":
    sys.exit(main())
