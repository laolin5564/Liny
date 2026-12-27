"""Offline question parsing and reply routing with synthetic public answer blocks."""

import copy
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import questions


def marker(question, **fields):
    return "LINY_QUESTION " + json.dumps(
        {"question": question, **fields}, ensure_ascii=False
    )


def text(body, **fields):
    return {"kind": "text", "body": body, **fields}


def turn(*blocks, **fields):
    return {
        "jid": "a" * 32,
        "sid": "b" * 32,
        "phase": "done",
        "blocks": [text(b) if isinstance(b, str) else b for b in blocks],
        **fields,
    }


class QuestionsTests(unittest.TestCase):
    def test_guidance_is_for_the_public_model_only(self):
        hint = questions.guidance(turn(phase="upload"))
        self.assertIn("无法继续", hint)
        self.assertIn("可省略", hint)
        self.assertIn("每行一个", hint)
        self.assertIn('LINY_QUESTION {"question":"...","options":["...","..."]}', hint)
        self.assertEqual(questions.guidance(turn(_parent="c" * 32)), "")
        self.assertEqual(questions.extract(turn(hint)), [])

    def test_multiple_questions_are_ordered_and_replayable(self):
        first = marker(
            "  要部署到哪里？ ", options=[" 本机", "测试机", "本机"], id="untrusted"
        )
        task = turn(
            text("还缺两项。", state="ok"),
            first,
            "",
            marker("Which branch?"),
            first,
            marker("Which branch?", options=["main", "dev"]),
            groupID="f" * 32,
            botName="同名成员",
        )
        saved = copy.deepcopy(task)
        result = questions.extract(task)
        self.assertEqual(task, saved)
        self.assertEqual(len(result), 2)
        self.assertEqual(
            [row["question"] for row in result], ["要部署到哪里？", "Which branch?"]
        )
        self.assertEqual(
            [row["options"] for row in result], [["本机", "测试机"], ["main", "dev"]]
        )
        for row in result:
            self.assertEqual(set(row), {"id", "question", "options"})
            self.assertRegex(row["id"], r"^[a-f0-9]{32}$")
        self.assertNotEqual(result[0]["id"], result[1]["id"])
        self.assertEqual(questions.extract(json.loads(json.dumps(task))), result)
        sibling = questions.extract(dict(task, jid="c" * 32))
        self.assertTrue({r["id"] for r in result}.isdisjoint(r["id"] for r in sibling))
        self.assertEqual(questions.extract(turn(first))[0], result[0])
        result[0]["options"].append("其他")
        self.assertEqual(task, saved)

    def test_display_merges_repeated_options_in_reply_order_across_blocks(self):
        first = marker("格式？", options=["PDF", "文本"])
        second = marker(" 格式？ ", options=["文本", "图片"])
        last = marker("目录？")
        task = turn(first + "\r\n", text(first, hidden=True), second + "\n" + last)
        expected = questions.extract(
            turn(marker("格式？", options=["PDF", "文本", "图片"]), last)
        )
        self.assertEqual(questions.extract(task), expected)
        self.assertTrue(questions.display_blocks(task["blocks"]))
        shown = "格式？\r\n• PDF\r\n• 文本\r\n• 图片\r\n"
        self.assertEqual(
            task["blocks"], [text(shown), text(first, hidden=True), text("目录？")]
        )
        self.assertFalse(questions.display_blocks(task["blocks"]))
        self.assertEqual(
            questions.display_text(first + "\r\n" + second + "\n" + last),
            shown + "目录？",
        )

    def test_only_the_public_trailer_is_replaced(self):
        sample = marker("示例问题")
        task = turn("```text", sample, "```", marker("目录？"))
        self.assertTrue(questions.display_blocks(task["blocks"]))
        self.assertEqual(
            task["blocks"], turn("```text", sample, "```", "目录？")["blocks"]
        )
        unfinished = turn("```text", sample)
        self.assertFalse(questions.display_blocks(unfinished["blocks"]))
        self.assertEqual(unfinished["blocks"][-1], text(sample))

    def test_unsupported_or_unfinished_turns_do_not_create_questions(self):
        row = marker("缺少哪个文件？")
        for phase in ("", "queued", "waiting", "run", "receive", "error", "cancelled"):
            self.assertEqual(questions.extract(turn(row, phase=phase)), [])
        for fields in (
            {"_parent": "parent"},
            {"error": "失败"},
            {"jid": ""},
            {"jid": None},
        ):
            self.assertEqual(questions.extract(turn(row, **fields)), [])
        for item in (
            None,
            3,
            {},
            {"phase": "done", "blocks": [text(row)]},
            {"phase": "done", "jid": "x", "blocks": row},
        ):
            self.assertEqual(questions.extract(item), [])

    def test_only_public_text_can_ask(self):
        row = marker("缺少哪个文件？")
        hidden = [
            {"kind": kind, "state": "ok", "body": row, "detail": row}
            for kind in (
                "tool",
                "command",
                "steer",
                "thinking",
                "subagent",
                "consult",
                "system",
            )
        ]
        task = turn(
            *hidden,
            None,
            [],
            {},
            text(42),
            text(row, state="busy"),
            text(row, state="error"),
            text(row, role="user"),
            text(row, hidden=True),
            text("处理完毕。", detail=row),
            _instruction=row,
            prompt=row,
        )
        self.assertEqual(questions.extract(task), [])
        for block in [
            *hidden,
            text(row, state="busy"),
            text(row, state="error"),
            text(row, role="user"),
            text(row, hidden=True),
        ]:
            self.assertEqual(questions.extract(turn(block)), [])
        self.assertEqual(
            questions.extract(turn(*hidden, row))[0]["question"], "缺少哪个文件？"
        )
        self.assertEqual(questions.extract(turn(row, "已有配置，任务完成。")), [])

    def test_protocol_examples_and_quotation_are_inert(self):
        row = marker("要用哪项？", options=["甲", "乙"])
        tick = "`"
        examples = [
            "示例：\n" + row,
            "Example:\n\n" + row,
            "输出格式如下：\n" + row,
            "  > " + row,
            "    " + row,
            "\t" + row,
            "$ echo " + row,
            "日志：\n" + row,
            tick + row + tick,
            tick * 3 + "json\n" + row + "\n" + tick * 3,
            "~~~json\n" + row,
            tick * 4 + "\n" + tick * 3 + "\n" + row,
            "内容\n" + row + "\n已经解决。",
            "正文里写 " + row,
            "> 请确认要用 A 还是 B？",
            "示例：\n请提供生产目录？",
            "~~~\nPlease choose A or B?",
        ]
        for value in examples:
            with self.subTest(value=value):
                self.assertEqual(questions.extract(turn(value)), [])
                self.assertEqual(questions.display_text(value), value)
        real = "~~~text\n" + row + "\n~~~\n" + marker("请提供路径")
        self.assertEqual(
            [r["question"] for r in questions.extract(turn(real))], ["请提供路径"]
        )
        self.assertIn(row, questions.display_text(real))

    def test_broken_markers_do_not_turn_into_free_text_requests(self):
        bad = [
            "",
            "{}",
            "[1]",
            "null",
            '"please choose A or B?"',
            "{broken",
            "[" * 2000,
            '{"question":false}',
            '{"question":" "}',
            '{"question":"\\ud800"}',
            '{"question":"请提供路径？","options":"a"}',
            '{"question":"Q?","options":["a",4]}',
            '{"question":"Q?","options":null}',
            '{"question":"a\\nb"}',
            '{"question":"Q?"} extra',
        ]
        for raw in bad:
            line = "LINY_QUESTION " + raw
            with self.subTest(raw=raw[:80]):
                self.assertEqual(questions.extract(turn(line)), [])
                self.assertEqual(questions.display_text(line), line)
        mixed = marker("Which server?") + "\nLINY_QUESTION {broken"
        self.assertEqual(questions.extract(turn(mixed))[0]["question"], "Which server?")

    def test_plain_request_requires_a_direct_question_or_instruction(self):
        for line in (
            "请确认要用 A 还是 B？",
            "请补充发票抬头。",
            "请提供分支名？",
            "能否告诉我是哪一个项目？",
            "你希望用哪个版本？",
            "Please choose A or B.",
            "Which option do you prefer?",
            "Could you provide the target URL?",
            "Please specify a folder.",
            "Do you prefer A or B?",
            "Which file should I edit?",
            "Which version would you like?",
            "Please confirm which model to use.",
            "请问你能提供项目路径吗？",
            "请确认是用本地还是远程。",
            "请明确目标分支名。",
        ):
            with self.subTest(line=line):
                body = "准备工作已完成。\n\n" + line + "\n"
                found = questions.extract(turn(body))
                self.assertEqual(
                    [(r["question"], r["options"]) for r in found], [(line, [])]
                )
                self.assertEqual(questions.display_text(body), body)
        task = turn("无法推断目标。请提供分支名？")
        self.assertEqual(questions.extract(task)[0]["question"], "请提供分支名？")

    def test_offers_rhetoric_and_resolved_questions_are_not_inbox_items(self):
        for line in (
            "需要我继续吗？",
            "请问是否需要我继续？",
            "请确认是否继续？",
            "接下来呢？",
            "问题解决了吗？",
            "请问这难道不合理吗？",
            "这个功能能做什么？",
            "请确认收到。",
            "你觉得呢？",
            "A 还是 B？",
            "请提供路径？\n已在项目设置中找到。",
            "请确认用 A 还是 B？已按原设置继续。",
            "为什么要这样做？",
            "Continue?",
            "Should I continue?",
            "Would you like me to proceed?",
            "Why not?",
            "Do you have any questions?",
            "Please let me know if you need more help.",
            "What is a test?",
            "可以提供摘要。",
            "请提供一下。",
            "请告诉我是否还要继续？",
            "Do you want me to continue or wait?",
            "Please share if you'd like more details.",
        ):
            with self.subTest(line=line):
                self.assertEqual(questions.extract(turn(line)), [])

    def test_display_keeps_surrounding_whitespace_and_unmarked_body(self):
        body = (
            "  摘要\r\n\r\n"
            + marker("用哪个？", options=["中文", "English"])
            + "\r\n"
            + marker("分支名？")
            + "\r\n"
        )
        shown = questions.display_text(body)
        self.assertEqual(
            shown, "  摘要\r\n\r\n用哪个？\r\n• 中文\r\n• English\r\n分支名？\r\n"
        )
        self.assertEqual(questions.display_text(shown), shown)
        self.assertEqual(
            questions.display_text("  普通文本。\r\n  "), "  普通文本。\r\n  "
        )

    def test_reply_names_the_original_task_and_question_without_tool_or_role_data(self):
        source = turn(
            {"kind": "tool", "detail": "PRIVATE_LOG"},
            marker("选用哪个格式？", options=["PDF", "Markdown"]),
            prompt="整理交付清单\n保留目录",
            assignment="负责导出",
            _instruction="PRIVATE_NOTE",
        )
        question = questions.extract(source)[0]
        reply = questions.reply_prompt(source, question, "第二个\n沿用原计划")
        for part in (
            source["jid"],
            question["id"],
            "原会话",
            "整理交付清单",
            "保留目录",
            "负责导出",
            "选用哪个格式？",
            "1. PDF",
            "2. Markdown",
            "第二个\n沿用原计划",
        ):
            self.assertIn(part, reply)
        self.assertNotIn("PRIVATE", reply)
        self.assertNotIn("LINY_QUESTION", reply)
        file_only = questions.reply_prompt(
            turn(prompt=""), {"question": "哪一页？"}, "第 2 页"
        )
        self.assertIn("原任务附件", file_only)
        self.assertNotIn("原选项", file_only)


if __name__ == "__main__":
    unittest.main()
