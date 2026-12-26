"""Manual acceptance must see the same files as Apply, without touching its journal."""

from copy import deepcopy
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, uid
from test_engine_agents import FakeLocal
import mergekit
import transport


class VerifyMergeTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="Liny 合并演练 ")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.enterContext(patch.dict(os.environ, HOME=str(root), ZDOTDIR=str(root)))
        self.project = root / "示例 项目"
        self.project.mkdir()
        self.file = self.project / "answer"
        self.before = "before\n1\n2\n3\n4\n5\nfixed\n"
        self.after = self.before.replace("before", "right")
        self.file.write_text(self.before)
        self.remote = FakeMini()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=FakeLocal())
        )
        self.client = Probe(root / "独立数据", self.remote)
        self.addCleanup(self.client.stop)
        self.jid = uid()

    def propose(self, **other):
        self.remote.edits[self.jid] = dict(answer=self.after.encode(), **other)
        self.client.command(
            dict(
                op="send",
                jid=self.jid,
                sid=uid(),
                project=str(self.project),
                prompt="修改首行",
                mode="edit",
                provider="claude",
                auto=False,
            )
        )
        self.client.idle()
        self.turn = self.client.turns[self.jid]
        self.assertEqual(self.turn["merge"], "preview", self.turn.get("error"))
        self.stage = self.client.stage(self.turn)
        self.assertFalse((self.stage / "result").exists())

    def merge(self, expected, op="apply"):
        self.client.command(dict(op=op, jid=self.jid))
        self.client.idle()
        self.assertEqual(self.turn["merge"], expected, self.turn.get("mergeError"))

    def verify(self, command, expected="passed"):
        def snapshot():
            return (
                transport._tree_digest(self.project),
                transport._tree_digest(self.stage / "integration"),
                deepcopy({k: v for k, v in self.turn.items() if k != "verifications"}),
            )

        before = snapshot()
        count = len(self.turn.get("verifications", []))
        self.client.command(dict(op="verify", jid=self.jid, command=command))
        self.client.idle()
        self.assertEqual(len(self.turn["verifications"]), count + 1)
        result = self.turn["verifications"][-1]
        self.assertEqual(result["state"], expected, result["output"])
        self.assertEqual(snapshot(), before)
        self.assertEqual(self.remote.attempts, [self.jid])
        return result

    def test_independent_edit_in_same_file_matches_actual_merge(self):
        (self.project / "old").write_text("remove")
        self.propose(old=None, added=b"added\n")
        self.file.write_text(self.before.replace("fixed", "user"))
        (self.project / "local").write_text("keep")
        check = self.verify(
            "cat answer; test ! -e old && grep -qx added added && "
            "grep -qx keep local && grep -qx right answer && grep -qx user answer"
        )
        self.assertEqual(check["output"], self.after.replace("fixed", "user"))
        self.merge("applied")
        self.assertEqual(transport._tree_digest(self.project), check["source"])

    def test_conflict_does_not_launch_command_and_can_be_retried(self):
        self.propose(added=b"new")
        self.file.write_text("same line edited locally\n")
        with patch.object(engine.competition.acceptance, "run") as run:
            failed = self.verify("true", "error")
            run.assert_not_called()
        self.assertIn("冲突", failed["output"])
        self.assertIn("answer", failed["output"])
        self.assertFalse(failed["source"])
        self.file.write_text(self.before)
        self.verify("grep -qx right answer && test -f added")

    def test_applied_respects_later_edits_and_reverted_rehearses_redo(self):
        self.propose()
        self.merge("applied")
        self.file.write_text(self.after.replace("right", "local"))
        check = self.verify("grep -qx local answer")
        self.assertEqual(check["source"], transport._tree_digest(self.project))
        self.file.write_text(self.after)
        self.merge("reverted", op="undo")
        self.file.write_text(self.before.replace("fixed", "user"))
        redo = self.verify("grep -qx right answer && grep -qx user answer")
        self.merge("applied")
        self.assertEqual(transport._tree_digest(self.project), redo["source"])

    def test_partial_merge_retries_only_unresolved_files(self):
        self.propose(second=b"new")
        self.file.write_text("conflict\n")
        self.merge("partial")
        (self.project / "second").write_text("later")
        self.file.write_text(self.before)
        check = self.verify("grep -qx later second && grep -qx right answer")
        self.merge("applied")
        self.assertEqual(transport._tree_digest(self.project), check["source"])

    def test_unchanged_batch_is_not_replayed_over_new_edits(self):
        self.propose()
        self.file.write_text(self.after)
        self.merge("unchanged")
        self.file.write_text("later\n")
        self.verify("grep -qx later answer")

    def test_now_ignored_edited_file_is_merged_like_apply(self):
        self.propose()
        (self.project / ".gitignore").write_text("answer\n")
        self.file.write_text(self.before.replace("fixed", "user"))
        check = self.verify("grep -qx right answer && grep -qx user answer")
        self.merge("applied")
        self.assertEqual(transport._tree_digest(self.project), check["source"])
        again = self.verify("grep -qx user answer")
        self.assertEqual(check["source"], again["source"])

    def test_omitted_local_paths_still_block_a_conflicting_addition(self):
        self.propose(extra=b"new\n")
        extra = self.project / "extra"
        (self.project / ".gitignore").write_text("extra\n")
        with patch.object(engine.competition.acceptance, "run") as run:
            extra.write_text("local\n")
            self.assertIn("extra", self.verify("true", "error")["output"])
            extra.unlink()
            extra.mkdir()
            self.assertIn("extra", self.verify("true", "error")["output"])
            extra.rmdir()
            extra.symlink_to("build/missing")
            self.assertIn("extra", self.verify("true", "error")["output"])
            run.assert_not_called()

    def test_switched_branch_cannot_report_success(self):
        mergekit._git(self.project, "init", "-q", "--template=", "-b", "original")
        self.propose()
        mergekit._git(self.project, "symbolic-ref", "HEAD", "refs/heads/other")
        with patch.object(engine.competition.acceptance, "run") as run:
            result = self.verify("true", "error")
            run.assert_not_called()
        self.assertIn("分支", result["output"])


if __name__ == "__main__":
    unittest.main()
