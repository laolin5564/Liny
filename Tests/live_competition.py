"""Explicit real subscription trial in a disposable, synthetic Python project."""

from pathlib import Path
import argparse
import json
import subprocess
import sys
import tempfile

from live_acceptance import Engine, SONNET, log, require, uid


ORIGINAL = '''def merge_intervals(rows):
    """Return ordered, non-overlapping inclusive intervals."""
    return list(rows)
'''
# Kept outside the candidates' code so their solutions cannot change the tests
# by editing the test runner in the project.
ORACLE = """python3 -B - <<'PYTHON'
from intervals import merge_intervals
from random import Random
cases = [
 ([], []),
 ([(7,7)], [(7,7)]),
 ([(1,3),(3,5),(6,8)], [(1,5),(6,8)]),
 ([(5,8),(0,9),(2,3),(5,8)], [(0,9)]),
 ([(-3,0),(-5,-4),(-2,-1)], [(-5,-4),(-3,0)]),
 ([(6,8),(0,2),(1,7)], [(0,8)]),
]
rng = Random(31)
for _ in range(200):
    rows = [tuple(sorted([rng.randint(-15,30),rng.randint(-15,30)])) for j in range(rng.randint(0,12))]
    # Double coordinates to distinguish merely adjacent integer endpoints.
    points = set()
    for a,b in rows:
        points.update(range(a*2,b*2+1))
    starts = [p//2 for p in sorted(points) if p-1 not in points]
    ends = [p//2 for p in sorted(points) if p+1 not in points]
    cases.append((rows,list(zip(starts,ends))))
for rows,expected in cases:
    copy = rows[:]
    actual = merge_intervals(rows)
    if actual != expected or rows != copy:
        raise ValueError((rows,actual,expected))
print('OK 206 checks')
PYTHON"""


def run(engine, participants):
    command = ([sys.executable, "-B"] if engine.suffix == ".py" else []) + [str(engine)]
    with tempfile.TemporaryDirectory(prefix="Liny-Competition-") as folder:
        root = Path(folder).resolve()
        project = root / "独立示例"
        project.mkdir()
        target = project / "intervals.py"
        target.write_text(ORIGINAL)
        group = uid()
        prompt = (
            "在示例中只修改 intervals.py 的 merge_intervals 函数。输入是闭区间整数二元组列表，"
            "每个起点小于等于终点，顺序任意。返回升序、按重叠合并后的二元组列表。"
            "共享端点算重叠，(0,1) 和 (2,3) 不重叠。处理重复、空列表、负数和包含。"
            "不要原地改变输入。必须用编辑工具保存文件。不要运行程序、联网、咨询或委派。"
            "不改其他文件，最后只用一句话概括算法。"
        )
        jobs = [
            dict(
                op="send",
                jid=uid(),
                sid=uid(),
                provider=p,
                groupID=group,
                teamFlow="competition",
                teamInputs=[],
                verificationCommand=ORACLE,
                assignment="独立实现并交付可验收的版本",
                project=str(project),
                mode="edit",
                auto=False,
                prompt=prompt,
                model=SONNET if p == "claude" else "",
                attachments=[],
            )
            for p in participants
        ]
        report = {"turns": {j["jid"]: {"label": j["provider"]} for j in jobs}}
        state = root / "Store"
        with Engine(command, state, report, timeout=320) as client:
            client.ready()
            for job in jobs:
                client.send(**job)
            client.wait(
                "候选完成",
                lambda _: all(
                    client.turns.get(j["jid"], {}).get("phase") == "done" for j in jobs
                ),
            )
            delivered = list(client.turns.values())
            ids = {t["teamSnapshot"] for t in delivered}
            require(len(ids) == 1 and "" not in ids, "基线不一致")
            require(len({t["sid"] for t in delivered}) == len(jobs), "会话串线")
            require(target.read_text() == ORIGINAL, "原件提前写入")
            require(len(delivered) == len(jobs), "漏掉候选")
            for t in delivered:
                k = t["verifications"][0]
                log(
                    "RESULT",
                    json.dumps(
                        dict(
                            model=t["liveModel"],
                            base=t["teamSnapshot"][:12],
                            candidate=k["source"][:12],
                            verdict=k["state"],
                            exit=k["exitCode"],
                            changes=len(t["files"]),
                            plus=sum(v["plus"] for v in t["files"]),
                            minus=sum(v["minus"] for v in t["files"]),
                            output=k["output"].strip()[:72],
                            verifySeconds=round(k["ended"] - k["started"], 3),
                            seconds=round(t["ended"] - t["started"], 2),
                        ),
                        ensure_ascii=False,
                    ),
                )
                require(
                    t["merge"] == "preview"
                    and [v["path"] for v in t["files"]] == ["intervals.py"],
                    "候选改动范围不符",
                )
                require(
                    k["state"] == "passed"
                    and k["exitCode"] == 0
                    and "OK 206" in k["output"],
                    "候选没有通过示例验收",
                )
                require(
                    k["command"] == ORACLE and k["source"] != t["teamSnapshot"],
                    "实测版本不符",
                )
            chosen = min(
                delivered,
                key=lambda t: (
                    sum(f["plus"] + f["minus"] for f in t["files"]),
                    t["provider"],
                ),
            )
            jid = chosen["jid"]
            client.change(jid, "apply", "applied")
            require(
                "OK 206"
                in subprocess.check_output(
                    ["/bin/zsh", "-lc", ORACLE], cwd=project, text=True
                ),
                "采纳后结果与验收不符",
            )
            client.change(jid, "undo", "reverted")
            require(target.read_text() == ORIGINAL, "撤回后原件改变")
            log("已独立复跑被选方案并撤回，原文件逐字一致。")
        with Engine(command, state, report, timeout=90) as client:
            client.ready()
            client.send(
                op="verify", jid=jid, command="printf 'negative-control'; exit 23"
            )
            client.wait(
                "失败验收",
                lambda _: len(client.turns[jid]["verifications"]) == 2
                and client.turns[jid]["verifications"][-1]["state"] != "running",
            )
            require(
                client.turns[jid]["verifications"][-1]["exitCode"] == 23, "失败被隐藏"
            )
            client.send(op="verify", jid=jid, command=ORACLE)
            client.wait(
                "重新验收",
                lambda _: len(client.turns[jid]["verifications"]) == 3
                and client.turns[jid]["verifications"][-1]["state"] != "running",
            )
            checks = client.turns[jid]["verifications"]
            require(
                [r["state"] for r in checks] == ["passed", "failed", "passed"],
                "验收历史错误",
            )
            require(len({r["source"] for r in checks}) == 1, "重验使用了不同版本")
            require(target.read_text() == ORIGINAL, "重新验收写入原件")
            log("重启，保留退出码 23；同一候选无需重新调用模型，复验通过。")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="实连测试，调用所选平台订阅。")
    parser.add_argument("engine", type=Path)
    parser.add_argument("--providers", nargs="+", default=["codex", "claude", "agy"])
    args = parser.parse_args()
    run(args.engine.resolve(strict=True), args.providers)
