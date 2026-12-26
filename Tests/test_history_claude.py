"""Read only generated transcripts, using the same stdin protocol as the SSH call."""

import json
import os
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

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
            frame("user", "<developer>隐藏内容</developer>"),
            frame("user", "下面是原会话的聊天记录，供理解上下文。"),
            frame("user", ("X" * 64 + "\n") * 4),
            frame(
                "assistant",
                [block("<analysis>未结束<analysis>内部</analysis>隐藏</analysis>")],
            ),
            frame("user", "<local-command-caveat>说明</local-command-caveat>"),
            frame(
                "user",
                "<command-name>/clear</command-name><command-args>参数</command-args>",
            ),
            frame("user", "[Request interrupted by user for tool use]"),
            frame(
                "user", "This session is being continued from a previous conversation."
            ),
            frame("user", "# AGENTS.md instructions for /example"),
            frame("user", "role=worker\n任务系统简报"),
            b"not json",
        )
        self.assertEqual(self.history(), [])

    def test_liny_attachments_base64_and_inline_private_tags(self):
        self.write(
            frame(
                "user",
                [
                    block("自定义 Bot 的角色指令"),
                    {
                        "type": "image",
                        "source": {"type": "base64", "data": "X" * 100000},
                    },
                    block("附上的文本文件 example.md\n文件内容\n（文件结束）"),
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
                    block("<system-reminder>系统提示</system-reminder>\n再核对一下"),
                    {"type": "document", "source": {"type": "text", "text": "文档"}},
                    block("附上的文本文件 demo.txt\n第二个附件"),
                    block("谢谢"),
                ],
            ),
        )
        self.assertEqual(
            self.history(),
            [
                {"role": "user", "text": "请查看这张图片"},
                {"role": "assistant", "text": "在这里。\n\n此处继续。"},
                {"role": "user", "text": "再核对一下\n\n谢谢"},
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
