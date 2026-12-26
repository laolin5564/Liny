"""Offline consultation tests using the same normalized events as Codex."""

from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import consultation
from provider_stream import PublicError, Stream


class ConsultationTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.workspace = root / "workspace"
        self.workspace.mkdir()
        self.stage = root / "job"
        self.inbox = self.stage / ".local"
        self.inbox.mkdir(parents=True)
        self.stop = threading.Event()
        self.real_run = consultation.provider_cli.run
        self.run = self.enterContext(patch.object(consultation.provider_cli, "run"))

    def ask(self):
        return consultation.ask_chatgpt(
            self.workspace,
            self.stage,
            "请问 ChatGPT，\n这个例子怎么改？",
            "引用的历史消息",
            "gpt-selected",
            "high",
            self.stop.is_set,
        )

    def test_fresh_thread_isolates_main_inbox_and_returns_only_final_text(self):
        for name in ("steer-open", "steer-0-example", "decision-example"):
            (self.inbox / name).write_text("主任务")
        answer = "第一行\n\n    原样保留缩进。"

        def respond(workspace, stage, message, options, emit, cancelled):
            stream = Stream("codex", options["model"], "", emit)
            stream._init(str(uuid.uuid4()), "gpt-actual")
            stream._answer("progress", "过程说明")
            stream._tool("read", "Read", {"file_path": "private.txt"})
            stream._output("read", "原始工具内容")
            stream._delta("final", answer[:3])
            stream._delta("final", answer[3:])
            stream._answer("final", answer)
            stream._complete({})
            stream.finish(0)

        self.run.side_effect = respond
        self.assertEqual(self.ask(), ("gpt-actual", answer))
        self.run.assert_called_once()
        workspace, stage, message, options, _, cancelled = self.run.call_args.args
        self.assertEqual(workspace, self.workspace)
        self.assertEqual(cancelled, self.stop.is_set)
        self.assertNotEqual(stage, self.stage)
        self.assertFalse(stage.exists())
        self.assertEqual(
            options,
            dict(
                provider="codex",
                mode="ask",
                model="gpt-selected",
                effort="high",
                native="",
                resume=False,
                consult=True,
            ),
        )
        prompt = "\n".join(p["text"] for p in message["message"]["content"])
        self.assertIn("引用的历史消息", prompt)
        self.assertTrue(prompt.endswith("请问 ChatGPT，\n这个例子怎么改？"))
        self.assertNotIn("主任务", prompt)
        self.assertEqual([p.read_text() for p in self.inbox.iterdir()], ["主任务"] * 3)

    def test_consult_rpc_excludes_commentary_even_when_no_final_arrives(self):
        cli = consultation.provider_cli
        self.run.side_effect = self.real_run
        self.enterContext(patch.object(cli, "_binary", return_value="fake-codex"))
        self.enterContext(patch.object(cli, "_account", return_value=[]))
        tid = str(uuid.uuid4())

        def simulate(
            argv, workspace, stage, options, stream, prompt, images, cancelled
        ):
            rpc = cli.codex_rpc.Session(
                stream, workspace, stage, options, prompt, images
            )
            self.assertTrue(rpc.thread["ephemeral"])
            self.assertEqual(rpc.thread["sandbox"], "read-only")
            self.assertNotIn("threadId", rpc.thread)
            rpc.response(
                dict(
                    id=2,
                    result=dict(
                        thread=dict(id=tid),
                        model="gpt-actual",
                        sandbox=dict(type="readOnly"),
                        approvalPolicy="never",
                        approvalsReviewer="user",
                    ),
                )
            )
            rpc.response(dict(id=3, result=dict(turn=dict(id="turn"))))

            def event(method, **params):
                rpc.event(
                    dict(
                        method=method,
                        params=dict(threadId=tid, turnId="turn", **params),
                    )
                )

            event("item/agentMessage/delta", itemId="status", delta="过程说明")
            event(
                "item/completed",
                item=dict(
                    type="agentMessage",
                    id="status",
                    phase="commentary",
                    text="过程说明",
                ),
            )
            if include_final:
                event(
                    "item/completed",
                    item=dict(
                        type="agentMessage",
                        id="reply",
                        phase="final_answer",
                        text="最终答案",
                    ),
                )
            event("turn/completed", turn=dict(id="turn", status="completed"))
            stream.finish(0)

        self.enterContext(patch.object(cli, "_codex", side_effect=simulate))
        include_final = True
        self.assertEqual(self.ask(), ("gpt-actual", "最终答案"))
        include_final = False
        with self.assertRaises(PublicError):
            self.ask()

    def test_failures_never_forward_partial_text_or_diagnostics(self):
        for case in ("missing-result", "error", "tool-only", "exception", "approval"):
            with self.subTest(case=case):

                def fail(workspace, stage, message, options, emit, cancelled):
                    stream = Stream("codex", "", "", emit)
                    stream._init(str(uuid.uuid4()), "gpt-actual")
                    if case == "tool-only":
                        stream._tool("tool", "Bash", {"command": "private"})
                        stream._output("tool", "private")
                        emit(dict(type="result", subtype="success", result=""))
                        return
                    stream._answer("partial", "private")
                    if case == "error":
                        emit(dict(type="result", is_error=True, result="private"))
                    elif case == "exception":
                        raise OSError("private")
                    elif case == "approval":
                        emit(dict(type="codexApproval", card={"id": "private"}))
                        stream._complete({})
                        stream.finish(0)

                self.run.side_effect = fail
                with self.assertRaises(PublicError) as error:
                    self.ask()
                self.assertNotIn("private", str(error.exception))
                self.assertFalse(self.run.call_args.args[1].exists())

    def test_cancelled_before_start_and_during_consultation(self):
        self.stop.set()
        with self.assertRaises(PublicError):
            self.ask()
        self.run.assert_not_called()
        self.stop.clear()

        def cancel(workspace, stage, message, options, emit, cancelled):
            self.stop.set()
            emit(dict(type="result", subtype="success", result="不能返回"))

        self.run.side_effect = cancel
        with self.assertRaises(PublicError):
            self.ask()
        self.run.assert_called_once()
        self.assertFalse(self.run.call_args.args[1].exists())


if __name__ == "__main__":
    unittest.main()
