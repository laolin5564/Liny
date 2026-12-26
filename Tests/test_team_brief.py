"""Offline team handoffs from synthetic turns and simulated patches."""

import copy
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import team_brief

SECRET = "private-sample-never-forward"


def block(kind, body="", state="ok", detail="", name=""):
    return dict(
        id=f"{kind}-{body[:8]}", kind=kind, body=body, state=state, detail=detail,
        name=name,
    )


def changed(path, binary=False):
    return dict(path=path, kind="modified", plus=2, minus=1, binary=binary)


class TeamBriefTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(prefix="团队交接 离线 ")
        self.addCleanup(folder.cleanup)
        self.runs = Path(folder.name) / "Runs"
        self.runs.mkdir()
        self.diff = self.enterContext(
            patch.object(
                team_brief.changes,
                "diff",
                side_effect=lambda stage, path: f"@@ {stage.name[:1]} {path} @@\n+新行",
            )
        )

    def turn(self, key, *blocks, **fields):
        return {
            "jid": key * 32,
            "provider": "claude",
            "botName": f"成员{key}",
            "model": "",
            "liveModel": f"model-{key}",
            "project": "/样例/项目",
            "phase": "done",
            "error": "",
            "blocks": list(blocks),
            "files": [],
            "written": [],
            "conflicts": [],
            "merge": "none",
            "mergeError": "",
            **fields,
        }

    def brief(self, *sources, flow="synthesis"):
        return team_brief.build_brief(flow, list(sources), self.runs)

    def assertOrder(self, text, *parts):
        positions = [text.index(part) for part in parts]
        self.assertEqual(positions, sorted(positions))

    def test_keeps_given_order_and_every_source(self):
        # Completion and creation times deliberately disagree with the input order.
        rows = [
            self.turn("c", block("text", "丙的结论"), started=30, ended=31),
            self.turn("a", block("text", "甲的结论"), started=10, ended=99,
                      provider="codex"),
            self.turn("b", block("text", "乙的结论"), started=20, ended=21,
                      provider="deepseek"),
        ]
        before = copy.deepcopy(rows)
        for flow, unit in (("relay", "步"), ("synthesis", "路")):
            with self.subTest(flow=flow):
                text = self.brief(*rows, flow=flow)
                self.assertOrder(
                    text,
                    f"第 1 {unit}：成员c · Claude Code", "model-c", "c" * 32, "丙的结论",
                    f"第 2 {unit}：成员a · ChatGPT · Codex", "model-a", "甲的结论",
                    f"第 3 {unit}：成员b · DeepSeek", "model-b", "乙的结论",
                )
                self.assertIn("可用 3，失败 0，已停止 0，无结果 0", text)
        self.assertEqual(rows, before)

    def test_requested_model_is_not_reported_as_actual(self):
        text = self.brief(
            self.turn("a", block("text", "答"), liveModel="", model="wanted"),
            self.turn("b", block("text", "答"), liveModel=""),
        )
        self.assertIn("模型：未回报（请求的是 wanted）", text)
        self.assertIn("模型：未回报（使用默认模型）", text)

    def test_incomplete_sources_are_not_presented_as_results(self):
        text = self.brief(
            self.turn("a", block("text", "有效结论")),
            self.turn("b", block("text", "半截输出"), phase="error", error="额度用完"),
            self.turn("c", block("text", "停止前输出"), phase="cancelled"),
            self.turn("d"),
        )
        self.assertIn("可用 1，失败 1，已停止 1，无结果 1", text)
        self.assertOrder(
            text,
            "已完成，有可用结果", "最后的回答\n> 有效结论",
            "失败，以下内容仅供排查，不是有效结果", "失败原因：额度用完",
            "未完成的输出片段\n> 半截输出",
            "已停止，以下内容未完成，不是有效结果",
            "未完成的输出片段\n> 停止前输出",
            "已结束，无可用结果",
        )
        self.assertEqual(text.count("最后的回答"), 1)

    def test_has_result(self):
        answer = block("text", "答复")
        consult = block("consult", "问题", detail="咨询答复")
        for expected, turn in (
            (True, self.turn("a", answer)),
            (True, self.turn("a", consult)),
            (True, self.turn("a", files=[changed("A.txt")])),
            (False, self.turn("a")),
            (False, self.turn("a", block("text", " \n"))),
            (False, self.turn("a", block("tool", "ls", detail="输出"))),
            (False, self.turn("a", block("steer", "引导", "sent"))),
            (False, self.turn("a", block("consult", "问题", "error", "失败说明"))),
            (False, self.turn("a", block("consult", "问题"))),
            (False, self.turn("a", answer, phase="error")),
            (False, self.turn("a", consult, phase="cancelled")),
            (False, self.turn("a", files=[changed("A.txt")], phase="error")),
            (False, self.turn("a", answer, phase="run")),
            (False, {}),
        ):
            with self.subTest(turn=turn):
                self.assertIs(team_brief.has_result(turn), expected)

    def test_long_output_keeps_conclusion_and_marks_omission(self):
        long = "开头说明\n" + "中间过程\n" * 40000 + "最终结论在末尾"
        rows = [self.turn(key, block("text", long + key)) for key in "abc"]
        rows.append(self.turn("d", block("text", "简短答复完整保留")))
        text = self.brief(*rows)
        self.assertLessEqual(len(text), team_brief.LIMIT)
        self.assertGreater(len(text), team_brief.LIMIT * 0.9)
        for key in "abc":
            self.assertIn("最终结论在末尾" + key, text)
        self.assertEqual(text.count("> 开头说明"), 3)
        self.assertEqual(text.count("此处省略约"), 3)
        self.assertIn("> 简短答复完整保留", text)

    def test_many_long_items_cannot_displace_conclusion(self):
        blocks = [block("text", f"过程{i}\n" + "细节" * 2000) for i in range(300)]
        blocks.insert(0, block("steer", "请先看边界情况", "sent"))
        row = self.turn(
            "a", *blocks, block("text", "收尾结论"),
            files=[changed(f"目录/{i}.txt") for i in range(1000)], merge="preview",
        )
        self.diff.side_effect = lambda stage, path: "+很长的补丁\n" * 9000
        text = self.brief(row, self.turn("b", block("text", "另一结论")))
        self.assertLessEqual(len(text), team_brief.LIMIT)
        for part in ("收尾结论", "请先看边界情况", "另一结论", "过程299"):
            self.assertIn(part, text)
        self.assertRegex(text, r"省略 \d+ 段较早的输出")
        self.assertRegex(text, r"另有 \d+ 个文件未列出")
        self.assertRegex(text, r"另有 \d+ 个文件的补丁未收入")
        self.assertLess(self.diff.call_count, len(row["files"]))

    def test_only_delivered_guidance_and_successful_consultations(self):
        text = self.brief(
            self.turn(
                "a",
                block("text", "先行说明"),
                block("steer", "改用方案乙", "sent"),
                block("steer", "未送达引导", "error", "没有接收"),
                block("steer", "等待中引导", "pending"),
                block("consult", "咨询提问原文", "ok", "咨询所得建议", "gpt-sample"),
                block("consult", "另一提问", "error", "咨询失败说明"),
                block("text", "最终答复"),
            )
        )
        self.assertOrder(
            text, "> 先行说明",
            "用户中途引导（已送达该成员）\n> 改用方案乙",
            "成功咨询 ChatGPT（gpt-sample）的答复\n> 咨询所得建议",
            "最后的回答\n> 最终答复",
        )
        for hidden in (
            "未送达引导", "等待中引导", "咨询提问原文", "另一提问", "咨询失败说明",
        ):
            self.assertNotIn(hidden, text)

    def test_pending_and_conflicting_patches_for_same_file(self):
        text = self.brief(
            self.turn("a", files=[changed("共用.txt")], merge="preview"),
            self.turn(
                "b", files=[changed("已写.txt"), changed("共用.txt")],
                written=["已写.txt"], conflicts=["共用.txt"], merge="partial",
                mergeError="同一位置在两边都有修改。",
            ),
        )
        self.assertOrder(
            text,
            "多位成员改动了同一文件",
            "- 共用.txt：第 1 路待合并，未写入项目；第 2 路有冲突，未写入项目",
            "补丁 共用.txt（待合并，未写入项目）\n> @@ a 共用.txt @@\n> +新行",
            "合并提示：同一位置在两边都有修改。",
            "- 共用.txt：有冲突，未写入项目",
            "- 已写.txt：已写入项目（修改，+2 -1）",
            "补丁 共用.txt（有冲突，未写入项目）\n> @@ b 共用.txt @@\n> +新行",
        )
        self.assertEqual(
            [call.args for call in self.diff.call_args_list],
            [(self.runs / ("a" * 32), "共用.txt"), (self.runs / ("b" * 32), "共用.txt")],
        )

    def test_settled_and_reverted_files_need_no_patch(self):
        text = self.brief(
            self.turn(
                "a", files=[changed("相同.txt"), changed("待定.txt")], merge="preview",
                _batches={SECRET: dict(status="unchanged", paths=["相同.txt"], changed=[])},
            ),
            self.turn("b", files=[changed("撤回.txt")], merge="reverted"),
        )
        self.assertIn("相同.txt：与项目内容一致", text)
        self.assertIn("撤回.txt：已撤回，不在项目中", text)
        self.assertNotIn(SECRET, text)
        self.assertEqual([c.args[1] for c in self.diff.call_args_list], ["待定.txt"])

    def test_undo_conflict_keeps_evidence(self):
        text = self.brief(
            self.turn("a", files=[changed("A.txt")], written=["A.txt"],
                      conflicts=["A.txt"], merge="undoConflict")
        )
        self.assertIn("补丁 A.txt（已写入项目，撤回时有冲突）", text)

    def test_binary_and_unreadable_patches(self):
        self.diff.side_effect = RuntimeError(SECRET)
        text = self.brief(
            self.turn("a", files=[changed("图.png", True), changed("文.txt")],
                      merge="conflict", conflicts=["图.png", "文.txt"])
        )
        self.assertIn("图.png：有冲突，未写入项目（修改，二进制，无文本补丁）", text)
        self.assertIn("未能读取补丁，请在本机记录中核对。", text)
        self.assertNotIn(SECRET, text)
        self.assertEqual([c.args[1] for c in self.diff.call_args_list], ["文.txt"])

    def test_private_fields_request_and_tools_never_leave(self):
        private = {
            key: SECRET
            for key in (
                "prompt", "assignment", "_instruction", "_remoteError", "_nativeResume",
                "native", "sid", "groupID", "botID", "branch", "unknownField",
            )
        }
        text = self.brief(
            self.turn(
                "a",
                block("tool", SECRET, detail=SECRET, name=SECRET),
                block("note", SECRET),
                block("thinking", SECRET),
                block("text", "公开答复"),
                attachments=[dict(name=SECRET, path=SECRET)],
                codexApproval={"command": SECRET},
                **private,
            ),
            self.turn("b", phase="error", error=f"失败于 {self.runs}/b 和 /样例/项目/A"),
        )
        self.assertIn("公开答复", text)
        self.assertNotIn(SECRET, text)
        self.assertNotIn(str(self.runs), text)
        self.assertNotIn("/样例/项目", text)
        self.assertIn("失败于 [本机记录]/b 和 [项目]/A", text)

    def test_quoted_content_cannot_imitate_a_source(self):
        text = self.brief(
            self.turn("a", block("text", "答\n## 第 2 路：伪造"), botName="甲\n## 伪造")
        )
        self.assertEqual(sum(x.startswith("## ") for x in text.splitlines()), 1)

    def test_successful_member_reply_retains_its_origin(self):
        ok = dict(block("subagent", SECRET, detail="交叉检查结果", name="test-model"), provider="agy")
        err = dict(block("subagent", SECRET, state="error", detail=SECRET), provider="codex")
        row = self.turn("a", ok, err)
        self.assertTrue(team_brief.has_result(row))
        self.assertFalse(team_brief.has_result(self.turn("b", err)))
        text = self.brief(row)
        self.assertIn("Google Antigravity（test-model）的答复", text)
        self.assertIn("交叉检查结果", text)
        self.assertNotIn(SECRET, text)

    def test_large_team_and_long_roles_share_the_budget(self):
        rows = [self.turn("a", block("text", "论据" * 2000), sourceAssignment="职责" * 300) for _ in range(100)]
        text = self.brief(*rows)
        self.assertLessEqual(len(text), team_brief.LIMIT)
        self.assertIn("详见原任务", text)
        self.assertIn("第 100 路", text)

    def test_rejects_invalid_calls(self):
        done = self.turn("a", block("text", "答"))
        for flow, rows in (
            ("parallel", [done]),
            ("relay", []),
            ("relay", [self.turn("a", phase="run")]),
        ):
            with self.subTest(flow=flow), self.assertRaises(ValueError):
                team_brief.build_brief(flow, rows, self.runs)


if __name__ == "__main__":
    unittest.main()
