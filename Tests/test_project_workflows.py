"""Real queues, durable checks, shell commands and merges with offline models."""

import json
from pathlib import Path
import shlex
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, block_call, engine, uid
from test_subagents import Runner


def automatic(key, command):
    return dict(id=key, name=f"检查 {key}", command=command, trigger="afterChanges")


def manual(jid, command):
    return dict(
        op="verify", jid=jid, command=command,
        workflowID="本地验收", workflowName="运行本地验收", requestID=uid(),
    )


class ProjectWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory(prefix="项目工作流 "))).resolve()
        self.project = self.root / "样例"
        self.project.mkdir()
        self.source = self.project / "answer"
        self.source.write_text("before\n")
        self.calls = self.root / "调用记录"
        self.log = shlex.quote(str(self.calls))
        self.runner = FakeMini()
        self.start()

    def start(self):
        self.c = Probe(self.root / "记录", self.runner)
        self.addCleanup(self.c.stop)
        self.c.restore()

    def send(self, *, edit=True, **options):
        msg = dict(op="send", jid=uid(), sid=uid(), project=str(self.project),
                   prompt="更新样例", mode="edit", auto=False) | options
        if edit:
            self.runner.edits[msg["jid"]] = {"answer": b"after\n"}
        self.c.command(msg)
        return msg

    def done(self, msg):
        self.c.idle()
        turn = self.c.turns[msg["jid"]]
        self.assertEqual(turn["phase"], "done", turn.get("error"))
        return turn

    def test_automatic_checks_are_ordered_isolated_and_do_not_gate_auto_merge(self):
        first = automatic("甲", f"echo first >> {self.log}\ncat answer\necho local > answer\ntouch scratch\nexit 7")
        second = automatic("乙", f"echo second >> {self.log}\n"
                           f"grep -qx before {shlex.quote(str(self.source))} && "
                           "test ! -e scratch && grep -qx after answer && echo passed")
        msg = self.send(auto=True, projectWorkflows=[first, first, second])
        turn = self.done(msg)
        self.assertEqual(turn["merge"], "applied")
        self.assertEqual(self.calls.read_text().splitlines(), ["first", "second"])
        self.assertEqual(self.source.read_text(), "after\n")
        self.assertFalse((self.project / "scratch").exists())
        a, b = turn["verifications"]
        self.assertEqual((a["state"], a["exitCode"]), ("failed", 7))
        self.assertEqual((b["state"], b["exitCode"]), ("passed", 0), b["output"])
        self.assertIn("after", a["output"])
        self.assertIn("passed", b["output"])
        self.assertEqual(a["source"], b["source"])
        self.assertLessEqual(a["ended"], b["started"])
        self.assertNotEqual(a["requestID"], b["requestID"])
        for check, row in [(a, first), (b, second)]:
            self.assertEqual(check["command"], row["command"])
            self.assertEqual(check["workflowID"], row["id"])
            self.assertEqual(check["workflowName"], row["name"])
            self.assertRegex(check["requestID"], r"^[0-9a-f]{32}$")
            self.assertGreaterEqual(check["ended"], check["started"])
            path = self.c.stage(turn) / "checks" / check["id"] / "output.log"
            self.assertTrue(path.read_text())
        self.c.command(msg)
        self.c.command(dict(op="undo", jid=turn["jid"]))
        self.c.idle()
        self.assertEqual(self.calls.read_text().splitlines(), ["first", "second"])
        self.assertEqual(self.source.read_text(), "before\n")

    def test_queued_snapshot_survives_restart_and_stays_out_of_prompts(self):
        row = automatic("本地构建", "echo PRIVATE_WORKFLOW_SCRIPT")
        with block_call(self.runner, "dispatch") as blocked:
            earlier = self.send(edit=False)
            self.assertTrue(blocked.wait(5))
            msg = self.send(sid=earlier["sid"], projectWorkflows=[row])
            row["command"] = "exit 42"
            self.c.shutdown()
        self.c.stop()
        self.start()
        turn = self.done(msg)
        [check] = turn["verifications"]
        self.assertEqual(check["state"], "passed", check["output"])
        self.assertIn("PRIVATE_WORKFLOW_SCRIPT", check["output"])
        self.assertEqual(turn["merge"], "preview")
        self.assertEqual(self.source.read_text(), "before\n")
        job = self.runner.jobs[turn["jid"]]
        for value in [job["message"], job["options"]]:
            payload = json.dumps(value, ensure_ascii=False)
            self.assertNotIn("PRIVATE_WORKFLOW_SCRIPT", payload)
            self.assertNotIn("projectWorkflows", payload)
        for event in self.c.history:
            if event["kind"] == "turn":
                self.assertNotIn("_projectWorkflows", event["turn"])
        for facts in [engine.context_journal.entries(turn, 1), engine.history_store.turn_entries(turn)]:
            text = json.dumps(facts, ensure_ascii=False)
            self.assertIn(row["name"], text)
            self.assertIn("退出码 0", text)
            self.assertNotIn("PRIVATE_WORKFLOW_SCRIPT", text)
        later = self.done(self.send(sid=msg["sid"]))
        self.assertNotIn("verifications", later)

    def test_restore_mid_command_skips_it_but_completes_remaining_plan_and_merge(self):
        before = automatic("一", f"echo A >> {self.log}")
        active = automatic("二", f"echo B >> {self.log}\necho started\nsleep 60")
        after = automatic("三", f"echo C >> {self.log}\ngrep -qx after answer")
        msg = self.send(auto=True, projectWorkflows=[before, active, after])
        self.c.event(msg["jid"], "verify", lambda t: "started" in t["verifications"][-1]["output"])
        turn = self.c.turns[msg["jid"]]
        path = self.c.stage(turn) / "turn.json"
        checkpoint = path.read_bytes()
        self.c.stop()
        self.assertEqual(self.calls.read_text(), "A\nB\n")
        self.assertEqual(self.source.read_text(), "before\n")
        # Simulate a hard exit before shutdown could journal the interruption.
        path.write_bytes(checkpoint)
        self.start()
        resumed = self.done(msg)
        a, b, c = resumed["verifications"]
        self.assertEqual([a["state"], b["state"], c["state"]], ["passed", "interrupted", "passed"])
        self.assertIn("started", b["output"])
        self.assertEqual(self.calls.read_text(), "A\nB\nC\n")
        self.assertEqual(self.source.read_text(), "after\n")
        self.assertEqual(resumed["merge"], "applied")
        self.assertEqual(self.runner.attempts, [msg["jid"]])

    def test_restore_after_merged_checkpoint_preserves_later_edits(self):
        def interrupt(_turn):
            self.c.close.set()
            raise RuntimeError("模拟写入后退出")

        with patch.object(self.c, "complete", side_effect=interrupt):
            msg = self.send(auto=True, projectWorkflows=[automatic("一", f"echo A >> {self.log}")])
            self.c.idle()
        self.c.stop()
        self.assertEqual(self.source.read_text(), "after\n")
        self.source.write_text("user edit\n")
        self.start()
        turn = self.done(msg)
        self.assertEqual(len(turn["verifications"]), 1)
        self.assertEqual(self.calls.read_text(), "A\n")
        self.assertEqual(self.source.read_text(), "user edit\n")
        self.assertEqual(self.runner.attempts, [msg["jid"]])

    def test_cancel_one_automatic_check_keeps_other_checks_and_merge_policy(self):
        plan = [automatic("一", "sleep 60"), automatic("二", "grep -qx after answer")]
        msg = self.send(auto=True, projectWorkflows=plan)
        self.c.event(msg["jid"], "verify", lambda t: t["verifications"][0]["source"])
        first = self.c.turns[msg["jid"]]["verifications"][0]
        self.c.command(dict(op="cancelCheck", jid=msg["jid"], checkID=first["id"]))
        turn = self.done(msg)
        self.assertEqual([c["state"] for c in turn["verifications"]], ["cancelled", "passed"])
        self.assertEqual(turn["merge"], "applied")
        self.assertEqual(self.source.read_text(), "after\n")

    def test_manual_replay_during_run_after_cancel_and_after_restart(self):
        msg = self.send()
        turn = self.done(msg)
        request = manual(msg["jid"], f"echo once >> {self.log}\necho active\nsleep 60")
        self.c.command(request)
        self.c.event(msg["jid"], "done",
                     lambda t: t.get("verifications") and "active" in t["verifications"][-1]["output"])
        self.c.command(request)
        [first] = turn["verifications"]
        self.c.command(dict(op="cancelCheck", jid=turn["jid"], checkID=first["id"]))
        self.c.idle()
        self.assertEqual(first["state"], "cancelled")
        self.c.command(request)
        self.c.stop()
        self.start()
        self.c.command(request)
        with self.assertRaisesRegex(ValueError, "另一项"):
            self.c.command(dict(request, command="exit 99"))
        retry = manual(msg["jid"], f"echo retry >> {self.log}\ngrep -qx after answer")
        self.c.command(retry)
        self.c.idle()
        self.c.command(retry)
        new = self.done(msg)
        self.assertEqual([c["state"] for c in new["verifications"]], ["cancelled", "passed"])
        self.assertEqual(self.calls.read_text(), "once\nretry\n")
        self.assertEqual(self.runner.attempts, [msg["jid"]])
        self.assertEqual(self.source.read_text(), "before\n")
        self.assertEqual(new["merge"], "preview")
        self.c.command(dict(op="verify", jid=turn["jid"], command="true"))
        self.c.idle()
        self.assertFalse({"workflowID", "workflowName", "requestID"} & new["verifications"][-1].keys())

    def test_no_extra_runs_on_chat_empty_goal_or_contest(self):
        plan = [automatic("跳过", f"echo unexpected >> {self.log}")]
        for options in (dict(mode="ask"), dict(edit=False), dict(projectWorkflows=[])):
            turn = self.done(self.send(**(dict(projectWorkflows=plan) | options)))
            self.assertNotIn("verifications", turn)
        for options in (dict(goalCommand="echo goal"),
                        dict(groupID=uid(), teamFlow="competition", teamInputs=[], verificationCommand="echo group")):
            turn = self.done(self.send(projectWorkflows=plan, **options))
            [check] = turn["verifications"]
            self.assertEqual(check["state"], "passed", check["output"])
            self.assertNotIn("workflowID", check)
        self.assertFalse(self.calls.exists())

    def test_host_only_checks_the_combined_candidate(self):
        self.c.stop()
        self.runner = Runner()
        self.runner.answers = {"agy": {"member": b"worker\n"}, "host": {"answer": b"after\n"}}
        with patch.object(engine.localrun, "LocalRunner", return_value=self.runner):
            self.start()
            msg = self.send(
                members=[dict(provider="agy", assignment="完善成员模块")], agentPresets=[],
                projectWorkflows=[automatic(
                    "联合", f"echo run >> {self.log}\ngrep -qx worker member && grep -qx after answer",
                )],
            )
            turn = self.done(msg)
        [check] = turn["verifications"]
        self.assertEqual(check["state"], "passed", check["output"])
        self.assertEqual(self.calls.read_text(), "run\n")
        [child] = [b for b in turn["blocks"] if b["kind"] == "subagent"]
        self.assertEqual(child["checkID"], check["id"])

    def test_malformed_automatic_and_manual_requests_do_not_launch(self):
        row = automatic("构建", "true")
        for plan in ({}, [None], [dict(row, trigger="manual")], [dict(row, id="../bad")],
                     [dict(row, id=".hidden")], [dict(row, name=" ")], [dict(row, command="\0")],
                     [row, dict(row, command="false")]):
            with self.subTest(plan=plan), self.assertRaises(ValueError):
                self.send(projectWorkflows=plan)
        self.assertFalse(self.runner.attempts)
        msg = self.send()
        turn = self.done(msg)
        for key in ("command", "workflowID", "workflowName", "requestID"):
            request = manual(msg["jid"], "true")
            del request[key]
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.c.command(request)
        self.assertNotIn("verifications", turn)
