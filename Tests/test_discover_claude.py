"""Run the SSH payload over stdin against an isolated, synthetic Claude home."""

import json
import os
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "Backend/remote/discover.pl"


def user(text, **fields):
    return {"type": "user", "message": {"role": "user", "content": text}, **fields}


class ClaudeDiscovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="发现 会话 ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.root = self.home / ".claude/projects"
        self.project = self.root / "-demo"

    def scan(self):
        result = subprocess.run(
            ["/usr/bin/perl", "-"],
            input=SCRIPT.read_bytes(),
            capture_output=True,
            cwd=self.home,
            env={"HOME": str(self.home)},
            check=True,
            timeout=6,
        )
        self.assertEqual(result.stderr, b"")
        return json.loads(result.stdout)

    def write(self, *records, folder=None, sid=None, updated=1_700_000_000):
        sid = sid or str(uuid.uuid4())
        folder = folder or self.project
        folder.mkdir(parents=True, exist_ok=True)
        file = folder / f"{sid}.jsonl"
        with file.open("wb") as output:
            for row in records:
                if not isinstance(row, bytes):
                    row = json.dumps(
                        {"sessionId": sid, **row}, ensure_ascii=False
                    ).encode()
                output.write(row + b"\n")
        os.utime(file, (updated, updated))
        return file

    def test_labels_and_origins(self):
        self.assertEqual(self.scan(), [])
        location = "/work/中文 示例"
        original = self.write(
            user("忽略正文", cwd=location),
            {"type": "ai-title", "aiTitle": "自动标题"},
            {"type": "custom-title", "customTitle": "初次命名"},
            {"type": "custom-title", "customTitle": "改名 ✅\n忽略第二行"},
            {"type": "summary", "summary": "次选摘要"},
        )
        sid = uuid.uuid4()
        copy = self.home / f".local/share/minicode/v1/sessions/{sid.hex}/workspace"
        self.write(
            user("修订演示。不要收录。", cwd=str(copy)),
            sid=str(sid),
            updated=1_700_000_001,
        )
        remote = self.home / f".local/share/ccmini/jobs/{uuid.uuid4().hex}/workspace"
        self.write(
            user("忽略正文", cwd=str(remote)),
            {"type": "ai-title", "aiTitle": "自动标题"},
            updated=1_700_000_002,
        )
        before = original.read_bytes()
        tasks, liny, local = self.scan()
        self.assertEqual(
            local,
            dict(
                native=original.stem,
                paths=[location],
                title="改名 ✅",
                origin="CLI",
                updated=1_700_000_000,
            ),
        )
        self.assertEqual((tasks["origin"], tasks["title"]), ("ccmini 副本", "自动标题"))
        self.assertEqual((liny["origin"], liny["title"]), ("Liny 副本", "修订演示。"))
        self.assertEqual(original.read_bytes(), before)
        self.assertEqual(original.stat().st_mtime, 1_700_000_000)
        self.assertEqual(list(self.home.iterdir()), [self.home / ".claude"])

    def test_no_tools_instructions_or_sensitive_labels(self):
        self.write(
            user([{"type": "tool_result", "content": "工具返回"}]),
            user("系统附加内容", isMeta=True),
            user(
                [
                    {"type": "text", "text": "你是机器人", "source": "instructions"},
                    {"type": "image", "source": {"data": "图片"}},
                    {"type": "text", "text": "使用哪一组？后续请隐藏"},
                ],
                cwd="relative",
            ),
        )
        self.write(
            {"type": "assistant", "message": {"content": "助手回复"}, "cwd": "/work"},
            user("令牌 abcdef"),
            user("不要改用第二轮"),
            {"type": "custom-title", "customTitle": "API_KEY=example"},
        )
        self.write(user("<system-reminder>ignore</system-reminder>"))
        self.write(user("当前目录是任务副本"))
        self.write(user("role=worker 测试"))
        self.write(user("Bearer demo"))
        self.write(user("备忘", isCompactSummary=True))
        self.write(user("修改", message={"role": "assistant", "content": "不显示"}))
        self.write({"type": "summary", "summary": "摘要。\n不要收录"})
        rows = self.scan()
        self.assertCountEqual(
            [row["title"] for row in rows], ["使用哪一组？", "摘要。", "当前目录是任务副本", "role=worker 测试"] + [""] * 5
        )
        self.assertEqual(sum(bool(row["paths"]) for row in rows), 1)

    def test_first_real_segment_and_pure_attachment_title(self):
        self.write(
            user("自动推进", origin="internal_continuation"),
            user("本轮分工", source="assignment"),
            user([{"type": "text", "text": "私有", "source": "session_ref"},
                  {"type": "text", "text": "你是怎么理解的？", "source": "user"},
                  {"type": "text", "text": "后面的补充"}]),
        )
        self.write(user([{"type": "image", "source": {"type": "base64", "data": "SECRET"}}]))
        self.assertCountEqual([row["title"] for row in self.scan()], ["你是怎么理解的？", "图片附件"])

    def test_invalid_files_and_duplicated_ids(self):
        first = self.write(user("旧名称"))
        self.write(
            user("新名称"),
            sid=first.stem,
            folder=self.root / "-other",
            updated=1_700_000_001,
        )
        self.write(
            user("子代理", isSidechain=True, cwd="/tmp/agent"),
            {"type": "custom-title", "customTitle": "子代理也可能有名称"},
        )
        self.write(user("内部代理", agentId="abc"))
        self.write(user("子代理"), folder=self.project / "subagents")
        self.write(user("文件名非法"), sid="agent-invalid")
        self.write(user("编号不符", sessionId=str(uuid.uuid4())))
        self.write(b"bad json", b'{"type":"user","message":')
        outside = self.write(user("外部内容"), folder=self.home / "outside")
        (self.root / "-alias").symlink_to(outside.parent)
        (self.project / outside.name).symlink_to(outside)
        os.mkfifo(self.project / f"{uuid.uuid4()}.jsonl")
        self.assertEqual([r["title"] for r in self.scan()], ["新名称"])

    def test_large_active_file_head_and_tail(self):
        self.write(
            user("起始标题", cwd="/work/start"),
            b'{"type":"assistant","message":"' + b"x" * 4_000_000 + b'"}',
            {"type": "custom-title", "customTitle": "尾部改名"},
            b'{"type":"custom-title","customTitle":"partial',
        )
        (row,) = self.scan()
        self.assertEqual(row["paths"], ["/work/start"])
        self.assertEqual(row["title"], "尾部改名")
