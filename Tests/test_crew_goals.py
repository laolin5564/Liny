"""Synthetic two-member goal with real candidate verification, integration and undo."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, uid
from test_subagents import text


STABLE = "a.txt"
TARGET = "src/library/beta.txt"
ORIGINAL = {STABLE: b"old retained file\n", TARGET: b"old target\n"}
DRAFT = {STABLE: b"retained\n", TARGET: b"draft\n"}
FINAL = {STABLE: b"retained\n", TARGET: b"repaired\n"}


def contents(project):
    return {str(p.relative_to(project)): p.read_bytes() for p in project.rglob("*") if p.is_file()}


class GoalRunner(FakeMini):
    """Both writers use one model. Only the selected participant can repair the draft."""

    def __init__(self, project, stable, target):
        super().__init__()
        self.project = project
        self.stable = stable
        self.target = target
        self.hosts = []
        self.return_to_first = False
        self.by_member = {stable: [], target: []}
        self.project_at_dispatch = {}

    def dispatch(self, jid, sid, base, message, options):
        self.project_at_dispatch[jid] = contents(self.project)
        super().dispatch(jid, sid, base, message, options)
        if options["provider"] == "agy":
            self.hosts.append(jid)
            if len(self.hosts) > (3 if self.return_to_first else 2):
                raise AssertionError("Unexpected extra host dispatch in fixture")
            return
        prompt = next(item["data"] for item in options["request"]["context"] if item["kind"] == "assignment")
        if "你的成员 ID 为" in text(message):
            raise AssertionError("内部委派进入了用户正文")
        [member] = [key for key in self.by_member if f"你的成员 ID 为 {key}" in prompt]
        self.by_member[member].append(jid)
        if member == self.stable:
            # An accidental second invitation is observable in both dispatches and files.
            data = DRAFT[STABLE] if len(self.by_member[member]) == 1 else b"unexpected retry\n"
            if self.return_to_first and len(self.by_member[member]) > 1:
                data = b"polished\n"
            self.edits[jid] = {STABLE: data}
        else:
            data = DRAFT[TARGET] if len(self.by_member[member]) == 1 else FINAL[TARGET]
            self.edits[jid] = {TARGET: data}


class CrewGoalTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory(prefix="Liny 目标协作 "))).resolve()
        self.project = root / "sample"
        for name, content in ORIGINAL.items():
            dest = self.project / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(content)
        self.stable, self.target = uid(), uid()
        self.runner = GoalRunner(self.project, self.stable, self.target)
        self.enterContext(patch.object(engine.localrun, "LocalRunner", return_value=self.runner))
        self.client = Probe(root / "store", self.runner)
        self.addCleanup(self.client.stop)
        self.client.configure_agents(dict(enabled=["agy", "codex"]))

    def test_changed_path_selects_one_writer_then_auto_applies_both_edits(self):
        # A diagnostic for beta.txt must not select the other member's a.txt suffix.
        self.check_goal(auto=True, diagnostic_path=TARGET, scopes=[])

    def test_scope_selects_one_writer_then_keeps_both_edits_for_manual_apply(self):
        # The reported file wasn't changed. Only the src/library scope covers it.
        self.check_goal(auto=False, diagnostic_path="src/library/report.txt", scopes=["src/library"])

    def check_goal(self, *, auto, diagnostic_path, scopes):
        diagnostic = f"{diagnostic_path}:8: expected repaired"
        # The command must see both members' changes in a disposable project.
        # A setup error (126) is distinct from the expected test failure (1).
        command = (
            f"grep -qx retained {STABLE} || exit 126\n"
            f"if grep -qx draft {TARGET}; then\n"
            f"  printf '%s\\n' '{diagnostic}'\n"
            "  exit 1\n"
            "fi\n"
            f"grep -qx repaired {TARGET} || exit 126\n"
            "printf '%s\\n' 'combined candidate passed'\n"
        )
        jid, sid = uid(), uid()
        common = dict(provider="codex", model="shared-model")
        self.client.command(dict(
            op="send", jid=jid, sid=sid, project=str(self.project),
            provider="agy", mode="edit", auto=auto, prompt="修复两个模块并通过验收",
            goalCommand=command, agentPresets=[], members=[
                dict(common, memberID=self.stable, assignment="修改保留模块",
                     writeScopes=[STABLE, "src/lib"]),
                dict(common, memberID=self.target, assignment="修改目标模块",
                     writeScopes=scopes, dependencies=[self.stable]),
            ],
        ))
        self.client.idle()
        first = self.client.turns[jid]
        self.assertEqual(first["phase"], "done", first["error"])
        [failure] = first["verifications"]
        self.assertEqual((failure["state"], failure["exitCode"]), ("failed", 1), failure["output"])
        self.assertIn(diagnostic, failure["output"])
        self.assertEqual(first["merge"], "preview")
        self.assertEqual(first["written"], [])
        self.assertEqual(first["goal"]["state"], "retrying", first["goal"]["detail"])
        next_jid = first["goal"]["nextJID"]
        self.assertEqual(set(self.client.turns), {jid, next_jid})
        retry = self.client.turns[next_jid]
        self.assertEqual(retry["phase"], "done", retry["error"])
        self.assertEqual(retry["goal"]["id"], jid)
        self.assertEqual(retry["goal"]["previousJID"], jid)
        self.assertEqual(retry["goal"]["round"], 2)
        self.assertEqual(retry["sid"], sid)
        self.assertEqual(retry["auto"], auto)

        stable, failing = [b for b in first["blocks"] if b["kind"] == "subagent"]
        self.assertEqual([stable["memberID"], failing["memberID"]], [self.stable, self.target])
        self.assertEqual(stable["changedPaths"], [STABLE])
        self.assertEqual(failing["changedPaths"], [TARGET])
        self.assertEqual(failing["dependencies"], [self.stable])
        self.assertEqual(failing["writeScopes"], scopes)
        self.assertTrue(all(b["mergeState"] == "merged" for b in (stable, failing)))
        for member in (stable, failing):
            self.assertEqual((member["checkID"], member["checkState"]), (failure["id"], "failed"))
            self.assertIn("联合验收未通过", member["checkDetail"])
        [selected] = [b for b in retry["blocks"] if b["kind"] == "subagent"]
        self.assertEqual(selected["memberID"], self.target)
        self.assertEqual(selected["followUpJID"], failing["id"])
        self.assertNotEqual(selected["id"], failing["id"])
        self.assertEqual(selected["dependencies"], [])
        self.assertEqual(selected["changedPaths"], [TARGET])
        self.assertEqual(selected["mergeState"], "merged")
        self.assertEqual(self.runner.by_member, {
            self.stable: [stable["id"]], self.target: [failing["id"], selected["id"]],
        })
        self.assertEqual(self.runner.hosts, [jid, next_jid])
        self.assertEqual(len(self.runner.attempts), 5)
        for card in (stable, failing, selected):
            self.assertEqual(self.runner.jobs[card["id"]]["options"]["model"], "shared-model")
        self.assertEqual(self.runner.jobs[jid]["files"], DRAFT)
        repair_job = self.runner.jobs[selected["id"]]
        self.assertEqual(repair_job["files"], DRAFT)
        self.assertNotIn(diagnostic, text(repair_job["message"]))
        self.assertIn(diagnostic, str(repair_job["options"]["request"]["context"]))
        self.assertEqual(self.runner.jobs[next_jid]["files"], FINAL)
        for before in self.runner.project_at_dispatch.values():
            self.assertEqual(before, ORIGINAL)

        [success] = retry["verifications"]
        self.assertEqual((selected["checkID"], selected["checkState"]), (success["id"], "passed"))
        self.assertIn("联合验收通过", selected["checkDetail"])
        self.assertEqual((success["state"], success["exitCode"]), ("passed", 0), success["output"])
        self.assertIn("combined candidate passed", success["output"])
        self.assertEqual(failure["command"], command)
        self.assertEqual(success["command"], command)
        self.assertNotEqual(failure["source"], success["source"])
        self.assertEqual(retry["goal"]["state"], "passed")
        self.assertEqual({f["path"] for f in retry["files"]}, set(FINAL))
        if not auto:
            self.assertEqual(retry["merge"], "preview")
            self.assertEqual(retry["written"], [])
            self.assertEqual(contents(self.project), ORIGINAL)
            self.client.command(dict(op="apply", jid=next_jid))
            self.client.idle()
        self.assertEqual(retry["merge"], "applied", retry["mergeError"])
        self.assertEqual(set(retry["written"]), set(FINAL))
        self.assertEqual(contents(self.project), FINAL)
        self.client.command(dict(op="undo", jid=next_jid))
        self.client.idle()
        self.assertEqual(retry["merge"], "reverted", retry["mergeError"])
        self.assertEqual(contents(self.project), ORIGINAL)
        self.assertEqual(len(self.runner.attempts), 5)

    def test_third_round_can_recall_first_writer_who_skipped_second_round(self):
        self.runner.return_to_first = True
        jid = uid()
        common = dict(provider="codex", model="shared-model")
        self.client.command(dict(
            op="send", jid=jid, sid=uid(), project=str(self.project),
            provider="agy", mode="edit", auto=True, prompt="分文件修复并通过验收",
            goalCommand=(
                f"if grep -qx draft {TARGET}; then echo {TARGET}:8; exit 1; fi\n"
                f"grep -qx repaired {TARGET} || exit 126\n"
                f"if grep -qx retained {STABLE}; then echo {STABLE}:2; exit 1; fi\n"
                f"grep -qx polished {STABLE} || exit 126"
            ),
            agentPresets=[], members=[
                dict(common, memberID=self.stable, assignment="修改基础模块"),
                dict(common, memberID=self.target, assignment="修改目标模块", dependencies=[self.stable]),
            ],
        ))
        self.client.idle()
        self.assertEqual(len(self.client.turns), 3)
        first = self.client.turns[jid]
        second = self.client.turns[first["goal"]["nextJID"]]
        third = self.client.turns[second["goal"]["nextJID"]]
        self.assertEqual([r["goal"]["state"] for r in (first, second, third)], ["retrying", "retrying", "passed"])
        [last] = [c for c in third["blocks"] if c["kind"] == "subagent"]
        self.assertEqual(last["memberID"], self.stable)
        self.assertEqual(last["followUpJID"], self.runner.by_member[self.stable][0])
        self.assertEqual([len(row) for row in self.runner.by_member.values()], [2, 2])
        self.assertEqual(contents(self.project), {STABLE: b"polished\n", TARGET: FINAL[TARGET]})
        self.client.command(dict(op="undo", jid=third["jid"]))
        self.client.idle()
        self.assertEqual(contents(self.project), ORIGINAL)
