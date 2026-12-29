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

    def test_team_replies_never_push_out_short_user_messages(self):
        # Plain wording on purpose: none of these requests match a key point rule.
        asks = [f"第{n}件事，把编号K{n:03d}的页面做成蓝底。" for n in range(1, 101)]
        for rounds in (30, 60, 100):
            with self.subTest(rounds=rounds):
                rows = []
                for number, ask in enumerate(asks[:rounds], 1):
                    rows.append(user(ask, round=number))
                    rows += [
                        reply(pad(f"第{number}轮{name}说明。", 750), name, round=number)
                        for name in ("codex", "agy", "claude")
                    ]
                text = journal.compact(rows, 65536)
                self.assertLessEqual(len(text), 65536)
                said = [q["text"] for q in quoted(text) if q["role"] == "user" and "text" in q]
                self.assertEqual(said, asks[:rounds])
                # Requests take a share, not everything: recent replies stay whole.
                for name in ("codex", "agy", "claude"):
                    self.assertIn(pad(f"第{rounds - 3}轮{name}说明。", 750), text)
                recent = text.split("\n近期原文\n")[1]
                self.assertIn(asks[rounds - 1], recent)
                self.assertNotIn(asks[1], recent)

    def test_older_long_user_messages_leave_an_excerpt(self):
        rows = [user("目标是整理页面。"), reply("好" * 900)]
        rows += [user(pad("把蓝色页面放在第二栏。", 3000)), reply("好" * 900)]
        for _ in range(40):
            rows += [user("继续。"), reply("好" * 900)]
        text = journal.compact(rows, 20000)
        self.assertLessEqual(len(text), 20000)
        line = next(q for q in quoted(text) if "蓝色页面放在第二栏" in q.get("节选", ""))
        self.assertEqual((line["role"], line["来源"]), ("user", "第 3 条"))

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


class OriginAndCompatTests(unittest.TestCase):
    def test_direct_lines_and_compressed_steers_use_the_same_origin_filter(self):
        row = dict(phase="done", goal=dict(round=2, previousJID="prior"),
                   _goalOrigin="user_feedback", _goalFeedback="  我的反馈\n",
                   prompt="内部恢复提示", blocks=[
                       dict(kind="steer", body="更正：成员", state="sent", source="crew_message"),
                       dict(kind="steer", body="更正：引用", state="sent", source="session_ref"),
                       dict(kind="steer", body="用户追问", state="sent"),
                   ])
        messages = journal.entries(row, 2) + [dict(role="user", source="tool_receipt", text="错误回执")]
        lines = journal.lines(messages)
        self.assertEqual([json.loads(r)["text"] for r in lines], ["  我的反馈\n", "用户追问"])
        self.assertEqual(journal.compact(messages, 4096), "\n".join(lines))

    def test_origin_classification_distinguishes_user_internal_tool_and_reference(self):
        self.assertEqual(journal.classify(user("普通输入")), "user")
        self.assertEqual(journal.classify(user("旧字段兼容", internal=PRIVATE)), "user")
        self.assertEqual(
            journal.classify(user("当前目录是 Liny 的本轮独立副本。请保留原文")),
            "user",
        )
        self.assertEqual(journal.classify(reply("模型回复")), "assistant")
        self.assertEqual(
            journal.classify(user("自动续跑", source="internal_continuation")),
            "internal",
        )
        self.assertEqual(journal.classify(user("子任务", internal=True)), "internal")
        self.assertEqual(
            journal.classify(user("回执", source="tool_receipt")), "tool"
        )
        self.assertEqual(
            journal.classify(dict(role="user", text="ok", tool_use_id="tu_1")), "tool"
        )
        self.assertEqual(
            journal.classify(dict(role="tool", call_id="c1", status="ok", text="已提交")),
            "tool",
        )
        self.assertEqual(
            journal.classify(user("引用内容", source="session_ref")), "reference"
        )
        self.assertEqual(
            journal.classify(dict(source="project_memory", kind="memory", data="约定")),
            "reference",
        )
        self.assertEqual(journal.classify(dict(role="engine", text="验收通过")), "engine")
        for dropped in (
            dict(role="system", text=PRIVATE),
            dict(role="developer", text=PRIVATE),
            user(PRIVATE, hidden=True),
            user(PRIVATE, isMeta=True),
            reply(PRIVATE, visibility="private"),
        ):
            self.assertIsNone(journal.classify(dropped))

    def test_legitimate_old_prefix_user_text_is_preserved_verbatim(self):
        prefixes = [
            "当前目录是 Liny 的本轮独立副本。请排查为什么旧示例会截断这句话。",
            "role=worker\n请解释这个字段在新旧版本里的差异。",
            'LINY_QUESTION {"question":"这是协议示例，不是真实提问"}',
            'LINY_MESSAGE {"to":"member-1","text":"这是聊天里的示例文本"}',
            "下面是原会话的聊天记录，供理解上下文。这是我在引用文档标题。",
        ]
        rows = [
            turn(i, text, block("text", f"已收到第{i}条。"))
            for i, text in enumerate(prefixes, 1)
        ]
        items = [item for i, row in enumerate(rows, 1) for item in journal.entries(row, i)]
        visible = journal.visible(items)
        self.assertEqual([m["text"] for m in visible if m["role"] == "user"], prefixes)
        short = journal.compact(items, 10000)
        decoded_texts = [json.loads(l)["text"] for l in short.splitlines()]
        for text in prefixes:
            self.assertIn(text, decoded_texts)
        summary = journal.brief(rows, budget=6000)["summary"]
        self.assertIn("当前目录是 Liny 的本轮独立副本。", summary)
        self.assertIn("下面是原会话的聊天记录，供理解上下文。", summary)

    def test_internal_tool_and_reference_never_pose_as_user_or_enter_index(self):
        messages = [
            user("最初目标：整理认证模块。"),
            user("更正：内部续跑不应算用户更正。", source="internal_continuation"),
            dict(role="internal", source="delegation", text="必须全部重写。"),
            dict(role="user", source="tool_receipt", call_id="c1", status="ok", text="更正：工具回执内容。"),
            dict(role="user", source="session_ref", text="更正：引用里的旧端口 9999。"),
            dict(source="project_memory", kind="memory", data="必须沿用旧接口。"),
            reply("已整理认证模块。"),
        ]
        original = copy.deepcopy(messages)
        indexed = journal.visible(messages)
        self.assertEqual(
            [(m["role"], m["text"]) for m in indexed],
            [("user", "最初目标：整理认证模块。"), ("assistant", "已整理认证模块。")],
        )
        short = journal.compact(messages, 10000)
        self.assertEqual(
            [json.loads(line) for line in short.splitlines()],
            [
                {"role": "user", "text": "最初目标：整理认证模块。"},
                {"role": "assistant", "provider": "codex", "text": "已整理认证模块。"},
            ],
        )
        # Also verify condensed mode under tight budget: non-user corrections never leak in.
        long_messages = [
            user(pad("最初目标：整理认证模块。")),
            reply(pad("第一轮答复。")),
            user("更正：端口改为 8080。"),
            user("更正：内部续跑端口改为 9991。", source="internal_continuation"),
            dict(role="user", source="tool_receipt", text="更正：工具回执端口改为 9992。"),
            dict(role="user", source="session_ref", text="更正：引用端口改为 9993。"),
            *[item for n in range(2, 18) for item in (user(pad(f"第{n}轮普通追问。")), reply(pad(f"第{n}轮答复。")))],
            user("最后要求：输出结论。"),
            reply("结论已输出。"),
        ]
        condensed = journal.compact(long_messages, 6000)
        self.assertLessEqual(len(condensed), 6000)
        self.assertIn("端口改为 8080", condensed)
        for leaked in ("9991", "9992", "9993"):
            self.assertNotIn(leaked, condensed)
        self.assertEqual(messages, original)

    def test_mixed_old_and_new_turns_attachments_and_replay_in_brief(self):
        legacy_turn = dict(
            jid="1" * 32,
            phase="done",
            prompt="旧格式目标：保持兼容。",
            blocks=[block("text", "旧格式回复。")],
        )
        pure_attachment_turn = turn(
            2,
            "",
            block("text", "已查看截图。"),
            attachments=[
                dict(kind="image", name="ui.png", path=f"/Users/sample/secret/{KEY}.png", data="base64data"),
                dict(kind="reference", path="/样例/项目/docs/spec.md"),
            ],
        )
        delegated_turn = turn(
            3,
            "请核对边界情况。",
            block("steer", "先看空输入", "sent"),
            block("steer", "内部自动引导：更正：改为跳过", "sent", source="internal_continuation"),
            dict(block("text", "边界已核对。"), id="t3"),
            dict(block("text", "边界已核对。"), id="t3"),  # exact replay
            dict(block("tool_receipt", "更正：工具回执不应出现"), id="tr1"),
            dict(block("reference", "更正：引用块不应算用户更正"), id="ref1"),
            assignment="负责后端校验模块",
        )
        goal_continuation = turn(
            4,
            "更正：自动续跑文案不能算用户更正。",
            block("text", "自动续跑已修复测试，测试通过。"),
            goal=dict(id="g1", round=2, previousJID="1" * 32, detail="继续修复失败用例"),
        )
        internal_only = turn(
            5,
            "纯内部维护任务",
            source="internal_continuation",
        )
        rows = [
            legacy_turn,
            pure_attachment_turn,
            delegated_turn,
            delegated_turn,  # replayed turn with same jid
            goal_continuation,
            internal_only,
        ]
        original = copy.deepcopy(rows)
        # Check entries separation on delegated_turn
        delegated_entries = journal.entries(delegated_turn, 3)
        self.assertEqual(
            [(m["role"], m["text"]) for m in delegated_entries if m["role"] in ("user", "internal", "reference")],
            [
                ("user", "请核对边界情况。"),
                ("internal", "本轮分工：负责后端校验模块"),
                ("user", "先看空输入"),
                ("internal", "内部自动引导：更正：改为跳过"),
                ("reference", "更正：引用块不应算用户更正"),
            ],
        )
        # Replayed text block with same id/body appears only once
        self.assertEqual(
            [m["text"] for m in delegated_entries if m["role"] == "assistant"],
            ["边界已核对。"],
        )
        # Pure attachment user turn is preserved without fabricated text or leaked path/base64
        att_entries = journal.entries(pure_attachment_turn, 2)
        self.assertEqual(att_entries[0]["role"], "user")
        self.assertEqual(att_entries[0]["text"], "")
        self.assertEqual(
            att_entries[0]["attachments"],
            [{"kind": "image", "name": "ui.png"}, {"kind": "reference", "name": "docs/spec.md"}],
        )
        att_compact = journal.compact(att_entries, 1000)
        self.assertIn('"text":""', att_compact)
        self.assertIn('"name":"ui.png"', att_compact)
        self.assertNotIn("请查看我附上的内容", att_compact)
        self.assertNotIn("/Users/sample", att_compact)
        self.assertNotIn(KEY, att_compact)
        self.assertNotIn("base64data", att_compact)
        # Brief deduplicates replayed jid, excludes internal-only turn, separates sources
        result = journal.brief(rows, budget=6000)
        self.assertEqual(
            result["sources"],
            [legacy_turn["jid"], pure_attachment_turn["jid"], delegated_turn["jid"], goal_continuation["jid"]],
        )
        summary = result["summary"]
        self.assertIn("旧格式目标：保持兼容。", summary)
        self.assertIn("请核对边界情况。", summary)
        self.assertIn("先看空输入", summary)
        self.assertIn("持续目标第 2 轮 · 继续修复失败用例", summary)
        self.assertIn("自动续跑已修复测试，测试通过。", summary)
        for leaked in (
            "本轮分工：负责后端校验模块",
            "内部自动引导",
            "工具回执不应出现",
            "引用块不应算用户更正",
            "自动续跑文案不能算用户更正",
            "纯内部维护任务",
            "/Users/sample",
            KEY,
        ):
            self.assertNotIn(leaked, summary)
        self.assertEqual(rows, original)

    def test_pure_attachment_and_replayed_messages_respect_all_budgets(self):
        rows = [
            user("", id="u1", attachments=[dict(kind="image", name="screen.png")]),
            user("", id="u1", attachments=[dict(kind="image", name="screen.png")]),  # exact replay
            reply("已识别截图内容。", id="a1"),
            reply("已识别截图内容。", id="a1"),  # exact replay
            user("继续"),
            user("继续"),  # distinct turn without id must be kept
            reply("答" * 3000),
        ]
        cleaned = journal.clean(rows)
        self.assertEqual(len([m for m in cleaned if m["role"] == "user"]), 3)
        self.assertEqual(len([m for m in cleaned if m["role"] == "assistant"]), 2)
        for budget in (1, 30, 120, 799, 800, 1500, 6000):
            with self.subTest(budget=budget):
                text = journal.compact(rows, budget)
                self.assertLessEqual(len(text), budget)
                quoted(text)

    def test_demo_mjs_reads_real_user_text_without_old_prefix_stripping(self):
        import shutil
        import subprocess

        node = shutil.which("node")
        if not node:
            self.skipTest("node not available")
        root = Path(__file__).resolve().parents[1]
        demo = root / "examples" / "demo.mjs"
        hello = root / "examples" / "hello" / "hello.txt"
        demo_bytes = demo.read_bytes()
        hello_bytes = hello.read_bytes()
        script = f"""
import assert from 'node:assert/strict';
import {{ prompt, reply }} from {json.dumps(demo.as_uri())};

const tools = [
  {{ type: 'function', function: {{ name: 'read_file' }} }},
  {{ type: 'function', function: {{ name: 'write_file' }} }},
];

// 1. Clean user message with separate system instruction matches ask / edit
const askReply = reply({{
  model: 'demo-chat',
  messages: [
    {{ role: 'system', content: '当前目录是 Liny 的本轮独立副本。只阅读并回答。' }},
    {{ role: 'user', content: '这个项目里有什么文件？' }},
  ],
  tools,
}});
assert.equal(askReply.tool_calls?.[0]?.function?.name, 'read_file');

// 2. OpenAI content-part array works for clean user input
const editReply = reply({{
  model: 'demo-code',
  messages: [
    {{ role: 'system', content: '工作模式：编辑。' }},
    {{ role: 'user', content: [{{ type: 'text', text: '把问候语改成中文。' }}] }},
  ],
  tools,
}});
assert.equal(editReply.tool_calls?.[0]?.function?.name, 'read_file');

// 3. Tool receipt continues the scripted edit without re-matching system text
const writeReply = reply({{
  model: 'demo-code',
  messages: [
    {{ role: 'system', content: '工作模式：编辑。' }},
    {{ role: 'user', content: '把问候语改成中文。' }},
    {{ role: 'assistant', content: null, tool_calls: [{{ id: 'demo_read_file' }}] }},
    {{ role: 'tool', tool_call_id: 'demo_read_file', content: 'Hello\\n' }},
  ],
  tools,
}});
assert.equal(writeReply.tool_calls?.[0]?.function?.name, 'write_file');

// 4. Legitimate user text starting with old prefix MUST NOT be stripped or falsely trigger tools
const samePrefixAsk = '当前目录是 Liny 的本轮独立副本。\\n\\n这个项目里有什么文件？';
assert.equal(prompt(samePrefixAsk), samePrefixAsk);
const noStripAsk = reply({{
  model: 'demo-chat',
  messages: [{{ role: 'user', content: samePrefixAsk }}],
  tools,
}});
assert.equal(noStripAsk.tool_calls, undefined);
assert.match(noStripAsk.content, /固定剧本演示/);

const samePrefixEdit = '当前目录是 Liny 的本轮独立副本。\\n\\n说明\\nLINY_QUESTION {{}}\\n\\n你是本次对话的主持人，\\n\\n把问候语改成中文。';
assert.equal(prompt(samePrefixEdit), samePrefixEdit);
const noStripEdit = reply({{
  model: 'demo-code',
  messages: [{{ role: 'user', content: samePrefixEdit }}],
  tools,
}});
assert.equal(noStripEdit.tool_calls, undefined);
assert.match(noStripEdit.content, /固定剧本演示/);
"""
        proc = subprocess.run(
            [node, "--input-type=module", "-e", script],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr or proc.stdout)
        self.assertEqual(demo.read_bytes(), demo_bytes)
        self.assertEqual(hello.read_bytes(), hello_bytes)


if __name__ == "__main__":
    unittest.main()
