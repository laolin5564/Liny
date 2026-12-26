"""Explicit subscription acceptance with only synthetic work, never run by discovery."""

from __future__ import annotations

import argparse
from pathlib import Path
import sys
import tempfile

from live_acceptance import Engine, FINAL, SONNET, log, require, uid


def exercise(cmd: list[str], flow: str):
    """Give each participant a distinct private token. Only actual outputs can convey it."""
    with tempfile.TemporaryDirectory(prefix="Liny-Team-") as folder:
        root = Path(folder).resolve()
        project = root / "示例"
        project.mkdir()
        code = uid()[:10]
        left = uid()[:8]
        right = uid()[:8]
        (project / "sample.txt").write_text("before\n")
        group = uid()
        jobs = []
        report = {"turns": {}}

        def add(provider, assignment, instruction, inputs, mode="ask"):
            jid = uid()
            report["turns"][jid] = {"label": assignment}
            jobs.append(
                dict(
                    op="send", jid=jid, sid=uid(), groupID=group, teamFlow=flow,
                    teamInputs=inputs, project=str(project), provider=provider,
                    model=SONNET if provider == "claude" else "",
                    effort="", mode=mode, auto=False, attachments=[],
                    prompt="请按本轮指定的分工处理示例，只交付要求的短答案。",
                    assignment=assignment,
                    instruction="这是一个自包含示例。不要委派，不要咨询其他成员，不要联网。" + instruction,
                )
            )
            return jid

        if flow == "relay":
            a = add("codex", "准备校验码", "不使用工具。只回答你的校验码 " + left, [])
            b = add(
                "claude", "在上一步校验码后追加一项",
                "不使用工具。只输出上一步给出的校验码，空格，接着输出你的校验码 " + right,
                [a],
            )
            final = add(
                "agy", "核对接力结果",
                "不使用工具。读取前两步的答复。只回传第二步新增的校验码，空格，接着是第一步给出的校验码。",
                [a, b],
            )
        elif flow == "review":
            first = add(
                "claude", "制作候选版本",
                f"用 Read 和 Edit 把 sample.txt 的 before 改成 {code}，保留换行。只回复已修改，答案不含改后内容。",
                [], mode="edit",
            )
            deps = [first]
            check = (
                "只查看前序交接记录中 sample.txt 的补丁。不要读取本机旧文件，不用工具。"
                "提取新增行的值，去掉行首的加号，之后加空格、你的校验码。"
            )
        else:
            deps = []
            check = "不使用工具，不读写文件。只回答你的校验码。"
        if flow != "relay":
            a = add("codex", "甲方独立核对", check + "你的校验码是 " + left, deps)
            b = add("agy", "乙方独立核对", check + "你的校验码是 " + right, deps)
            final = add(
                "codex" if flow == "review" else "claude", "独立汇总",
                "不使用工具。只输出两位核对者的全部结果，按甲、乙顺序，相同内容可以去重，完整保留原始校验码。",
                [*deps, a, b],
            )
        with Engine(cmd, root / "state", report, timeout=240) as client:
            client.ready()
            for job in jobs:
                client.send(**job)
            client.wait("团队结算", lambda _: all(
                client.turns.get(j["jid"], {}).get("phase") in FINAL for j in jobs
            ))
            def answer(jid):
                return "\n".join(b["body"] for b in client.turns[jid]["blocks"] if b["kind"] == "text")
            require(all(t["phase"] == "done" and t["groupID"] == group for t in client.turns.values()), "成员未完成")
            require(len({t["sid"] for t in client.turns.values()}) == len(jobs), "会话未隔离")
            require(left in answer(a) and right not in answer(a), "甲方核对未通过")
            if flow == "relay":
                require(left in answer(b) and right in answer(b), "第二步未拿到第一步答复")
                require(client.turns[b]["accepted"] >= client.turns[a]["ended"], "第二步启动过早")
                require(answer(final).find(right) < answer(final).find(left), "第三步未区分新增和原始校验码")
            else:
                require(right in answer(b) and left not in answer(b), "乙方核对未通过")
            require(left in answer(final) and right in answer(final), "末位未拿到两份答复")
            require(client.turns[final]["teamMissing"] == [], "汇总来源不完整")
            require(client.turns[final]["accepted"] >= max(client.turns[v]["ended"] for v in (a, b)), "汇总过早")
            if flow == "review":
                require(client.turns[first]["merge"] == "preview", "执行者结果未进入待合并")
                require(code not in answer(first), "候选答案意外泄漏了补丁标记")
                require(code in answer(a) and code in answer(b), "复核人未读取改动证据")
                require(client.turns[a]["teamSnapshot"] == client.turns[b]["teamSnapshot"], "复核基线不一致")
                client.send(op="diff", jid=first, path="sample.txt")
                diff = client.wait("候选补丁", lambda e: e["kind"] == "diff")
                require("+" + code in diff["text"], "补丁内容不一致")
            require((project / "sample.txt").read_text() == "before\n", "示例原件意外改变")
            log("通过", flow, "验证，交接结果完整，启动时序正确，原件未变。")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="用独立临时项目核验多模型流程，调用已登录的三种订阅。")
    parser.add_argument("engine", type=Path)
    parser.add_argument("--flow", choices=["review", "synthesis", "relay"], default="synthesis")
    args = parser.parse_args()
    path = args.engine.resolve(strict=True)
    exercise(([sys.executable, "-B"] if path.suffix == ".py" else []) + [str(path)], args.flow)
