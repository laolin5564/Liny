"""Read only generated transcripts, using the same stdin protocol as the SSH call."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import context_journal

SCRIPT = Path(__file__).resolve().parents[1] / "Backend/remote/history.pl"


def frame(role, content, *, model=None, mid=None, **fields):
    return {
        "type": role,
        "message": {"role": role, "content": content, "id": mid, "model": model},
        **fields,
    }


def block(text, **fields):
    return {"type": "text", "text": text, **fields}


class ClaudeHistory(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="独立 对话 ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.root = self.home / ".claude/projects"
        self.project = self.root / "-demo"
        self.sid = str(uuid.uuid4())

    def read(self, *args):
        return subprocess.run(
            ["/usr/bin/perl", "-", *args],
            input=SCRIPT.read_bytes(),
            capture_output=True,
            cwd=self.home,
            env={"HOME": str(self.home)},
            timeout=6,
        )

    def history(self):
        result = self.read(self.sid)
        result.check_returncode()
        self.assertEqual(result.stderr, b"")
        return json.loads(result.stdout)

    def write(self, *items, folder=None, sid=None):
        folder = folder or self.project
        folder.mkdir(parents=True, exist_ok=True)
        sid = sid or self.sid
        file = folder / (sid + ".jsonl")
        with file.open("wb") as stream:
            for item in items:
                if isinstance(item, bytes):
                    stream.write(item + b"\n")
                else:
                    stream.write(
                        json.dumps(
                            {"sessionId": sid, **item}, ensure_ascii=False
                        ).encode()
                        + b"\n"
                    )
        return file

    def test_no_input_missing_unknown_or_other_session(self):
        self.assertEqual(self.history(), [])
        self.write(frame("user", "其他对话"), sid=str(uuid.uuid4()))
        self.assertEqual(self.history(), [])
        for args in [
            (),
            (self.sid, self.sid),
            ("../" + self.sid,),
            (self.sid + "\n",),
            ("BAD",),
        ]:
            with self.subTest(args=args):
                result = self.read(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(result.stdout)
                self.assertEqual(result.stderr.strip(), b"invalid_session")

    def test_text_only_in_order_no_tool_result_or_reasoning(self):
        file = self.write(
            frame("user", "第一行\n第二行", uuid="1", cwd="/work"),
            frame("user", "重复投递", uuid="1"),
            frame(
                "assistant",
                [
                    {"type": "thinking", "thinking": "隐藏推理", "text": "无效文本"},
                    {"type": "redacted_thinking", "data": "内容"},
                    {"type": "tool_use", "name": "Read", "input": {"text": "请求"}},
                    block("检查中…"),
                ],
                mid="answer",
            ),
            frame("user", [{"type": "tool_result", "content": [block("工具返回")]}]),
            frame("assistant", [block("检查中…完成"), block("第二段。")], mid="answer"),
            frame("assistant", [block("还有一段")], mid="answer"),
            frame("user", "第一行\n第二行", uuid="2"),
            frame("assistant", "0"),
            b'{"type": "assistant", "message":',
        )
        original = file.read_bytes()
        self.assertEqual(
            self.history(),
            [
                {"role": "user", "text": "第一行\n第二行"},
                {"role": "assistant", "text": "检查中…完成\n\n第二段。\n\n还有一段"},
                {"role": "user", "text": "第一行\n第二行"},
                {"role": "assistant", "text": "0"},
            ],
        )
        self.assertEqual(file.read_bytes(), original)
        self.assertEqual(list(self.home.iterdir()), [self.home / ".claude"])

    def test_private_frames_and_generated_instructions(self):
        self.write(
            frame("system", "系统信息"),
            {"type": "attachment", "message": {"role": "user", "content": "附件"}},
            {"type": "user", "message": {"role": "assistant", "content": "矛盾"}},
            frame("user", "子代理", isSidechain=True),
            frame("assistant", "代理", agentId="demo"),
            frame("assistant", "子任务", parent_tool_use_id="tool"),
            frame("user", "系统", isMeta=True),
            frame("user", "压缩", isCompactSummary=True),
            frame("user", "结果", toolUseResult={"text": "结果"}),
            frame("assistant", "合成", model="<synthetic>"),
            frame("assistant", "私有", isVisibleInTranscript=False),
            frame("assistant", "其他会话", sessionId=str(uuid.uuid4())),
            frame("assistant", [block("隐藏", visibility="private")]),
            frame("assistant", [block("QUJD", encoding="base64")]),
            frame("assistant", [block("内部", isInternal=True)]),
            frame("assistant", [block("不可见", isVisible=False)]),
            frame("assistant", "thinking: private"),
            frame("assistant", "<|channel|>analysis"),
            frame("user", "<developer>隐藏内容</developer>", source="developer"),
            frame("user", "下面是原会话的聊天记录，供理解上下文。", source="history"),
            frame("user", ("X" * 64 + "\n") * 4, encoding="base64"),
            frame(
                "assistant",
                [block("<analysis>未结束<analysis>内部</analysis>隐藏</analysis>")],
            ),
            frame("user", "<local-command-caveat>说明</local-command-caveat>", isMeta=True),
            frame(
                "user",
                "<command-name>/clear</command-name><command-args>参数</command-args>",
                isMeta=True,
            ),
            frame("user", "[Request interrupted by user for tool use]", isSynthetic=True),
            frame(
                "user", "This session is being continued from a previous conversation.",
                origin="internal_continuation",
            ),
            frame("user", "# AGENTS.md instructions for /example", source="instructions"),
            frame("user", "role=worker\n任务系统简报", source="assignment"),
            frame("user", "引用", inputSource="session_ref"),
            frame("user", "工具返回", tool_use_id="tu-1"),
            b"not json",
        )
        self.assertEqual(self.history(), [])

    def test_liny_attachments_base64_and_inline_private_tags(self):
        self.write(
            frame(
                "user",
                [
                    block("自定义 Bot 的角色指令", source="instructions"),
                    {
                        "type": "image",
                        "source": {"type": "base64", "data": "X" * 100000},
                    },
                    block("附上的文本文件 example.md\n文件内容\n（文件结束）", source="attachment"),
                    block("请查看这张图片"),
                ],
                cwd=f"/home/demo/.local/share/minicode/v1/sessions/{self.sid.replace('-', '')}/workspace",
            ),
            frame(
                "assistant",
                [
                    block("<thinking>不显示\n私有</thinking>在这里。"),
                    block("data:image/png;base64,QUJD"),
                    block("X" * 200),
                    block("此处<analysis>省略</analysis>继续。"),
                    block("<thinking>未结束"),
                ],
            ),
            frame(
                "user",
                [
                    block("<system-reminder>系统提示</system-reminder>", isMeta=True),
                    block("再核对一下"),
                    {"type": "document", "source": {"type": "text", "text": "文档"}},
                    block("附上的文本文件 demo.txt\n第二个附件", source="attachment"),
                    block("谢谢"),
                ],
            ),
        )
        self.assertEqual(
            self.history(),
            [
                {"role": "user", "text": "请查看这张图片",
                 "attachments": [{"kind": "image", "name": "图片附件"}]},
                {"role": "assistant", "text": "在这里。\n\n此处继续。"},
                {"role": "user", "text": "再核对一下\n\n谢谢",
                 "attachments": [{"kind": "file", "name": "文件附件"}]},
            ],
        )

    def test_no_links_nested_files_or_special_files(self):
        file = self.write(frame("user", "外部"), folder=self.home / "outside")
        self.write(frame("user", "子代理"), folder=self.project / "subagents")
        (self.root / "-directory-link").symlink_to(file.parent)
        (self.project / file.name).symlink_to(file)
        special = self.root / "-special"
        special.mkdir()
        os.mkfifo(special / file.name)
        self.assertEqual(self.history(), [])

    def test_relocated_transcript_picks_latest(self):
        old = self.write(frame("user", "旧文件"))
        os.utime(old, (1, 1))
        self.write(frame("user", "新文件"), folder=self.root / "-new")
        self.assertEqual(self.history(), [{"role": "user", "text": "新文件"}])

    def test_rewind_follows_last_visible_branch_through_invisible_nodes(self):
        self.write(
            frame("user", "共同问题", uuid="q", parentUuid=None),
            frame("assistant", "旧答案", uuid="old", parentUuid="q", mid="answer"),
            frame("user", "旧分支追问", uuid="old-q", parentUuid="old"),
            frame("assistant", "新答案", uuid="new", parentUuid="q", mid="answer"),
            frame(
                "assistant",
                [{"type": "tool_use", "name": "Read", "input": {"path": "私有路径"}}],
                uuid="call",
                parentUuid="new",
            ),
            {"type": "progress", "uuid": "progress", "parentUuid": "call"},
            frame(
                "user",
                [{"type": "tool_result", "content": "工具返回"}],
                toolUseResult={"text": "工具正文"},
                uuid="result",
                parentUuid="progress",
            ),
            frame(
                "assistant",
                [{"type": "thinking", "thinking": "推理"}],
                uuid="private",
                parentUuid="result",
            ),
            frame("user", "自动消息", uuid="meta", parentUuid="private", isMeta=True),
            frame("assistant", "最终结果", uuid="answer", parentUuid="meta"),
            frame("user", "最终追问", uuid="final", parentUuid="answer"),
            frame(
                "assistant",
                "迟到的子代理",
                uuid="late",
                parentUuid="old-q",
                isSidechain=True,
            ),
            {"type": "system", "uuid": "sys", "parentUuid": "old-q"},
        )
        self.assertEqual(
            self.history(),
            [
                {"role": "user", "text": "共同问题"},
                {"role": "assistant", "text": "新答案"},
                {"role": "assistant", "text": "最终结果"},
                {"role": "user", "text": "最终追问"},
            ],
        )

    def test_legacy_prefix_then_linked_fork(self):
        self.write(
            frame("user", "旧版问题"),
            frame("assistant", "旧版回复", uuid="start"),
            {"type": "progress", "uuid": "boundary"},
            frame("user", "已撤回", uuid="old", parentUuid="boundary"),
            frame("user", "保留这条", uuid="new", parentUuid="boundary"),
        )
        self.assertEqual(
            [r["text"] for r in self.history()], ["旧版问题", "旧版回复", "保留这条"]
        )

    def test_missing_parent_root_or_cycle_cannot_rejoin_another_branch(self):
        for parent in (None, "absent", "reply"):
            with self.subTest(parent=parent):
                self.write(
                    frame("user", "之前的分支", uuid="old", parentUuid=None),
                    frame("user", "当前问题", uuid="q", parentUuid=parent),
                    frame("assistant", "当前答复", uuid="reply", parentUuid="q"),
                )
                self.assertEqual(
                    [r["text"] for r in self.history()], ["当前问题", "当前答复"]
                )

    def test_mixed_legacy_and_clean_turns_with_internal_tool_ref_and_replay(self):
        liny_cwd = f"/home/demo/.local/share/minicode/v1/sessions/{self.sid.replace('-', '')}/workspace"
        file = self.write(
            # 1. Legacy Liny frame: role prompt + image + text attachment + real prompt
            frame(
                "user",
                [
                    block("当前目录是 Liny 的本轮独立副本。请用中文回答。"),
                    {"type": "image", "source": {"type": "base64", "data": "A" * 512}},
                    block("附上的文本文件 notes.md\n旧附件正文\n（文件结束）"),
                    block("旧会话目标：整理配置。"),
                ],
                uuid="legacy-u1",
                parentUuid=None,
                cwd=liny_cwd,
            ),
            frame("assistant", "已整理旧配置。", uuid="legacy-a1", parentUuid="legacy-u1", mid="m1"),
            # 2. New clean frame: pure user input without legacy prefix
            frame("user", "推送上线吧", uuid="new-u2", parentUuid="legacy-a1", cwd="/work/project"),
            # Exact replay of user frame must not duplicate
            frame("user", "推送上线吧", uuid="new-u2", parentUuid="legacy-a1", cwd="/work/project"),
            # 3. Internal continuation, tool receipt and quoted reference frames must not enter index
            frame("user", "内部续跑：更正：继续检查", uuid="int-1", parentUuid="new-u2", isInternal=True),
            frame("user", "压缩摘要：更正：改为旧方案", uuid="cmp-1", parentUuid="int-1", isCompactSummary=True),
            frame(
                "user",
                [{"type": "tool_result", "tool_use_id": "tu-1", "content": [block("工具回执：ok")]}],
                toolUseResult={"status": "ok"},
                uuid="tool-1",
                parentUuid="cmp-1",
            ),
            frame(
                "user",
                [
                    block("引用的会话片段：更正：端口用 9999", source="session_ref"),
                    block("内部委托：仅负责测试", visibility="internal"),
                    {"type": "image", "source": {"type": "base64", "data": "B" * 512}},
                    block("请结合截图核对发布清单。"),
                ],
                uuid="new-u3",
                parentUuid="tool-1",
                cwd="/work/project",
            ),
            # 4. Chunked + replayed assistant reply with same message id
            frame("assistant", [block("核对中")], uuid="new-a3a", parentUuid="new-u3", mid="m3"),
            frame("assistant", [block("核对中，清单已确认。")], uuid="new-a3b", parentUuid="new-a3a", mid="m3"),
            frame("assistant", [block("核对中，清单已确认。")], uuid="new-a3b", parentUuid="new-a3a", mid="m3"),
        )
        original = file.read_bytes()
        messages = self.history()
        self.assertEqual(
            messages,
            [
                # No source tags on the old blocks. Do not guess where the prompt began.
                {"role": "user", "text": "当前目录是 Liny 的本轮独立副本。请用中文回答。\n\n"
                 "附上的文本文件 notes.md\n旧附件正文\n（文件结束）\n\n旧会话目标：整理配置。",
                 "attachments": [{"kind": "image", "name": "图片附件"}]},
                {"role": "assistant", "text": "已整理旧配置。"},
                {"role": "user", "text": "推送上线吧"},
                {"role": "user", "text": "请结合截图核对发布清单。",
                 "attachments": [{"kind": "image", "name": "图片附件"}]},
                {"role": "assistant", "text": "核对中，清单已确认。"},
            ],
        )
        self.assertEqual(file.read_bytes(), original)
        self.assertEqual(list(self.home.iterdir()), [self.home / ".claude"])

        # Feed parsed Claude history + structured non-user records into context_journal.compact
        combined = [
            *messages,
            {"role": "user", "source": "internal_continuation", "text": "更正：内部续跑不能算用户发言。"},
            {"role": "user", "source": "tool_receipt", "call_id": "c1", "status": "ok", "text": "更正：工具回执。"},
            {"role": "user", "source": "session_ref", "text": "更正：引用里的旧规则。"},
        ]
        compacted = context_journal.compact(combined, 10000)
        parsed = [json.loads(line) for line in compacted.splitlines()]
        self.assertEqual(parsed, messages)

    def test_legitimate_protocol_text_and_multiline_messages_survive_unchanged(self):
        legit = [
            "role=worker\n\n  保留这一行  \n",
            "附上的文本文件如何命名？",
            "当前目录是 Liny 的本轮独立副本。为什么？",
            "项目中的文件或文件夹：docs/README.md",
            "下面是原会话的聊天记录，供理解上下文。",
            "  <developer>示例</developer>\n\n  ",
            'LINY_QUESTION {"question":"示例问题，不代表真实提问"}',
            'LINY_MESSAGE {"to":"worker-1","text":"正文里讨论协议"}',
            "你是本次对话的主持人，请说明为什么不能按前缀裁剪。",
            "本轮分工：请不要删除这行标题\n第二行讨论 当前目录是 Liny 的本轮独立副本。与 role=worker。",
        ]
        items = []
        parent = None
        for idx, text in enumerate(legit, 1):
            uid = f"u-{idx}"
            aid = f"a-{idx}"
            items.append(frame("user", text, uuid=uid, parentUuid=parent, cwd="/work/project"))
            items.append(frame("assistant", f"收到第 {idx} 条。", uuid=aid, parentUuid=uid, mid=f"m-{idx}"))
            parent = aid
        file = self.write(*items)
        original = file.read_bytes()
        messages = self.history()
        self.assertEqual([m["text"] for m in messages if m["role"] == "user"], legit)
        self.assertEqual(len(messages), 2 * len(legit))
        self.assertEqual(file.read_bytes(), original)

    def test_liny_cwd_keeps_all_user_segments_and_attachment_only_turns(self):
        cwd = f"/home/demo/.local/share/minicode/v1/sessions/{self.sid.replace('-', '')}/workspace"
        file = self.write(
            frame("user", [block("  A", source="user"), block("B\n "), block("内部", source="system")],
                  cwd=cwd, uuid="u1"),
            frame("user", [{"type": "image", "filename": "/private/shot.png",
                            "source": {"type": "base64", "data": "SECRET"}}], cwd=cwd, uuid="u2"),
            frame("user", "重复投递", uuid="u2"),
        )
        original = file.read_bytes()
        rows = self.history()
        self.assertEqual(rows, [
            {"role": "user", "text": "  A\n\nB\n "},
            {"role": "user", "text": "", "attachments": [{"kind": "image", "name": "shot.png"}]},
        ])
        self.assertEqual(file.read_bytes(), original)
        self.assertEqual([json.loads(x) for x in context_journal.lines(rows)], rows)

    def test_compressed_claude_history_keeps_opening_correction_and_latest(self):
        items = []
        parent = None
        filler = "这里是合成的长段落背景说明。" * 40
        for idx in range(1, 15):
            uid = f"u-{idx}"
            aid = f"a-{idx}"
            if idx == 1:
                text = "最初目标：核对历史导入。\n" + filler
            elif idx == 4:
                text = "更正：导出编码统一使用 UTF-8。\n" + filler
            elif idx == 14:
                text = "最后要求：输出验收摘要。"
            else:
                text = f"第 {idx} 轮正常追问。\n" + filler
            items.append(frame("user", text, uuid=uid, parentUuid=parent, cwd="/work/project"))
            items.append(frame("assistant", f"第 {idx} 轮回复。\n" + filler, uuid=aid, parentUuid=uid, mid=f"m-{idx}"))
            parent = aid
        file = self.write(*items)
        original = file.read_bytes()
        messages = self.history()
        self.assertEqual(len(messages), 28)
        compacted = context_journal.compact(messages, 3000)
        self.assertLessEqual(len(compacted), 3000)
        for expected in ("最初目标：核对历史导入。", "导出编码统一使用 UTF-8", "最后要求：输出验收摘要。"):
            self.assertIn(expected, compacted)
        self.assertEqual(file.read_bytes(), original)
