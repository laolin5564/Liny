"""Offline summaries of long synthetic conversations."""

import copy
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import context_journal as journal

PRIVATE = "private-sample-never-forward"
KEY = "sk-" + "sample0" * 5
FILLER = "这里是合成的背景叙述，"


def user(text, **fields):
    return dict(role="user", text=text, **fields)


def reply(text, provider="codex", **fields):
    return dict(role="assistant", provider=provider, text=text, **fields)


def block(kind, body="", state="ok", detail="", **fields):
    return dict(id=kind, kind=kind, body=body, state=state, detail=detail, name="", **fields)


def turn(number, prompt, *blocks, **fields):
    return {
        "jid": f"{number:032x}",
        "sid": "a" * 32,
        "project": "/样例/项目",
        "provider": "codex",
        "phase": "done",
        "prompt": prompt,
        "error": "",
        "started": number,
        "blocks": list(blocks),
        "files": [],
        "written": [],
        "conflicts": [],
        "merge": "none",
        "mergeError": "",
        "_instruction": PRIVATE,
        **fields,
    }


def pad(text, size=2000):
    return text + (FILLER * (size // len(FILLER) + 1))[: size - len(text)]


def quoted(text):
    return [json.loads(line) for line in text.splitlines() if line.startswith("{")]


class CompactTests(unittest.TestCase):
    def test_short_history_is_verbatim_and_in_the_existing_format(self):
        messages = [user("问题\n第二行"), reply("答复"), dict(role="system", text=PRIVATE)]
        text = journal.compact(messages, 1000)
        self.assertEqual(
            text,
            '{"role":"user","text":"问题\\n第二行"}\n'
            '{"role":"assistant","provider":"codex","text":"答复"}',
        )
        self.assertEqual(journal.compact([], 1000), "")
        self.assertEqual(journal.compact(messages, 0), "")

    def test_48_long_rounds_keep_goal_correction_and_latest_request(self):
        messages = []
        for number in range(1, 49):
            prompt = f"第{number}次提问。"
            if number == 1:
                prompt = "开头目标是整理协议。"
            elif number == 5:
                prompt = "更正：协议编号是 7。"
            elif number == 48:
                prompt = "末轮要求输出对照表。"
            messages += [user(pad(prompt)), reply(pad(f"第{number}次答复。"))]
        original = copy.deepcopy(messages)
        for budget in (12000, 65536):
            with self.subTest(budget=budget):
                text = journal.compact(messages, budget)
                self.assertLessEqual(len(text), budget)
                for value in ("开头目标", "协议编号是 7", "末轮要求输出对照表", "第48次答复"):
                    self.assertIn(value, text)
                correction = next(
                    q for q in quoted(text) if "协议编号是 7" in q.get("节选", "")
                )
                self.assertEqual(correction["role"], "user")
                self.assertEqual(correction["来源"], "第 9 条")
                self.assertEqual(correction["类别"], "用户更正")
        self.assertEqual(messages, original)

    def test_huge_answer_and_long_lists_do_not_displace_requests(self):
        items = "\n".join(f"{n}. 已修改 file{n}.py，测试通过。" for n in range(4000))
        rows = [
            user("目标是保持兼容。"),
            user("更正：端口用 7000。"),
            reply("答" * 90000 + "\n\n结论是采用方案乙。"),
            user("最近要求：只处理第二节。"),
            reply(items + "\n末尾结论。"),
        ]
        text = journal.compact(rows, 20000)
        self.assertLessEqual(len(text), 20000)
        for value in ("保持兼容", "端口用 7000", "方案乙", "只处理第二节", "末尾结论"):
            self.assertIn(value, text)

    def test_newer_corrections_win_when_space_runs_out(self):
        rows = []
        for number in range(200):
            rows += [user(f"更正：参数{number}为新值。" + "补" * 200), reply("好" * 900)]
        text = journal.compact(rows, 9000)
        self.assertLessEqual(len(text), 9000)
        self.assertIn("参数199为新值", text)
        self.assertIn("参数190为新值", text)
        self.assertNotIn("参数50为新值", text)

    def test_every_budget_is_respected_even_with_escapes(self):
        rows = [user("\x01" * 5000), reply('"\\\n' * 5000), user("更正：用 7。" * 500)]
        for budget in (1, 30, 200, 799, 800, 900, 2000, 9000):
            with self.subTest(budget=budget):
                text = journal.compact(rows, budget)
                self.assertLessEqual(len(text), budget)
                quoted(text)  # Every quotation is still complete JSON.

    def test_credentials_and_reasoning_never_appear(self):
        rows = [
            user(f"更正：密钥是 {KEY}，password=abc12345，端口必须是 7。"),
            reply(f"<think>{PRIVATE}</think>\n公开答复"),
            reply(f"<thinking>尚未结束 {PRIVATE}"),
            reply(f"公开前言\n  <reasoning>中断的推理 {PRIVATE}"),
        ]
        for text in (
            journal.compact(rows, 10000),
            journal.compact([*rows, reply("长" * 5000)], 3000),
        ):
            for value in (KEY, "abc12345", PRIVATE):
                self.assertNotIn(value, text)
            self.assertIn("端口必须是 7", text)
        self.assertIn("公开答复", journal.compact(rows, 10000))
        self.assertIn("公开前言", journal.compact(rows, 10000))
        plain = "标签 <think> 只在句中说明，password = get_value() 也保留。"
        self.assertIn(plain, journal.compact([reply(plain)], 1000))


class BriefTests(unittest.TestCase):
    def test_latest_corrections_keep_their_order_and_source(self):
        same = "更正：请使用最新批准的项目目录作为本次工作的唯一来源。"
        other = "更正：输出目录跟随项目目录，沿用原有的文件名和格式。"
        decisions = "必须保留完整输入文件，导出时继续复用现有设置。"
        corrections = [f"更正：滚动窗口的初始宽度请统一设置为第{n}档。" for n in range(10)]
        rows = [
            turn(1, "最初目标"),
            turn(2, same),
            turn(3, decisions + same + other),
            turn(4, "".join(corrections)),
            turn(5, "最后要求"),
        ]
        text = journal.brief(rows)["summary"]
        self.assertEqual(text.count(same), 1)
        self.assertIn("第 3 轮 · 用户：" + same, text)
        self.assertLess(text.index(decisions), text.index(same))
        self.assertLess(text.index(same), text.index(other))
        self.assertLess(text.index(corrections[-2]), text.index(corrections[-1]))
        self.assertNotIn(corrections[0], text)

    def test_same_claim_by_different_providers_keeps_both_sources(self):
        claim = "尚未运行新增的测试用例，需要检查实际执行结果。"
        rows = [
            turn(1, "分别检查", block("text", claim)),
            turn(2, "再检查", block("text", claim), provider="claude"),
            turn(3, "汇总", block("text", "已汇总。")),
        ]
        text = journal.brief(rows)["summary"]
        self.assertEqual(text.count(claim), 2)

    def test_sources_and_origins_are_distinct(self):
        rows = [
            turn(1, "目标是整理协议。", block("text", "已修改说明文件。")),
            turn(
                2,
                "更正：协议编号是 7。",
                block("steer", "先处理附录", "sent"),
                block("steer", "没有送达", "error"),
                block("tool", PRIVATE, detail=PRIVATE),
                block("text", "测试已经通过。下一步核对附录。"),
                files=[dict(path="a.txt", kind="modified"), dict(path="b.txt", kind="added")],
                written=["a.txt"],
                merge="partial",
                verifications=[
                    dict(command="make check", state="passed", exitCode=0, output=PRIVATE),
                    dict(command="make check", state="failed", exitCode=2, output=PRIVATE),
                ],
                questions=[dict(id="q", question="是否保留附录？", options=[])],
            ),
            turn(3, "运行中", block("text", "未结束"), phase="run"),
            turn(4, "最近要求是输出表格。", block("text", "表格完成。")),
        ]
        original = copy.deepcopy(rows)
        result = json.loads(json.dumps(journal.brief(rows)))
        self.assertEqual(rows, original)
        self.assertEqual(result["sources"], [rows[i]["jid"] for i in (0, 1, 3)])
        text = result["summary"]
        for value in (
            "第 1 轮 · 用户：目标是整理协议",
            "第 2 轮 · 用户：更正：协议编号是 7",
            "先处理附录",
            "第 2 轮 · ChatGPT · Codex：测试已经通过",
            "第 2 轮：实际验收未通过，命令 make check，退出码 2",
            "已写入项目：a.txt",
            "待合并，未写入项目：b.txt",
            "仍待用户回答：是否保留附录？",
            "第 3 轮 · 用户：最近要求是输出表格",
        ):
            self.assertIn(value, text)
        for value in (PRIVATE, "没有送达", "未结束", "实际验收通过"):
            self.assertNotIn(value, text)

    def test_unfinished_turns_need_visible_text_and_are_marked(self):
        rows = [
            turn(1, "失败且无正文", phase="error", error="中断"),
            turn(2, "停止前的要求", block("text", "部分答复"), phase="cancelled"),
            turn(
                3, "失败前的要求", block("text", "半份答复"), phase="error",
                error="无法读取 /Users/sample/secret\n第二行",
            ),
        ]
        result = journal.brief(rows)
        self.assertEqual(result["sources"], [rows[1]["jid"], rows[2]["jid"]])
        text = result["summary"]
        self.assertIn("本轮已停止，非最终结果", text)
        self.assertIn("本轮执行失败，非最终结果", text)
        self.assertNotIn("失败且无正文", text)
        self.assertNotIn("/Users/sample", text)

    def test_member_reply_survives_merge_conflicts(self):
        old = block(
            "subagent", "分工", "error",
            "旧版成员答复\n\n未并入主持人的副本。文件冲突，涉及 a.txt", provider="agy",
        )
        new = block(
            "subagent", "分工", "ok", "新版成员答复", provider="grok",
            mergeState="conflict", mergeDetail="b.txt 有冲突",
        )
        failed = block("subagent", "分工", "error", PRIVATE, provider="agy")
        items = journal.entries(turn(1, "请分工", old, new, failed), 1)
        replies = [m for m in items if m["role"] == "assistant"]
        self.assertEqual([m["text"] for m in replies], ["旧版成员答复", "新版成员答复"])
        self.assertIn("涉及 a.txt", replies[0]["merge"])
        self.assertEqual(replies[1]["merge"], "b.txt 有冲突")
        summary = journal.brief([turn(1, "请分工", old, new, failed)])["summary"]
        self.assertIn("b.txt 有冲突", summary)
        self.assertNotIn(PRIVATE, summary)

    def test_long_brief_respects_budget_and_old_records(self):
        rows = [turn(1, pad("开头目标。"), block("text", "答" * 50000))]
        rows += [turn(n, pad(f"第{n}次。"), block("text", pad("答复。"))) for n in range(2, 48)]
        rows[4]["prompt"] = pad("更正：协议编号是 7。")
        rows.append(turn(48, pad("末轮要求。"), block("text", pad("末轮答复。"))))
        for budget in (6000, 2000, 300, 20, 0):
            with self.subTest(budget=budget):
                summary = journal.brief(rows, budget)["summary"]
                self.assertLessEqual(len(summary), budget)
                if budget >= 2000:
                    for value in ("开头目标", "协议编号是 7", "末轮要求", "末轮答复"):
                        self.assertIn(value, summary)
        old = dict(jid="b" * 32, phase="done", prompt="旧问题", blocks=[])
        self.assertIn("旧问题", journal.brief([old])["summary"])
        self.assertEqual(journal.brief([]), {"summary": "", "sources": []})


if __name__ == "__main__":
    unittest.main()
