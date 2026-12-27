"""Offline checkpoints, failures and replay of real local change batches."""

import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import changes
import workflow


class Interrupted(BaseException):
    """A process disappearing between the worktree journal and the turn journal."""


class WorkflowTest(unittest.TestCase):
    def test_path_conflicts_explain_the_repair_before_retry(self):
        for reason, action in (("path", "核对冲突路径"), ("path_collision", "重命名")):
            with self.subTest(reason=reason):
                self.assertIn(action, workflow.explain(reason))
                self.assertIn("重试", workflow.explain(reason))

    def setUp(self):
        folder = TemporaryDirectory(prefix="MiniCode 离线写回 ")
        self.addCleanup(folder.cleanup)
        home = Path(folder.name).resolve()
        self.project = home / "项目"
        self.project.mkdir()
        self.stage = home / "任务"
        self.stage.mkdir()
        self.saved = self.stage / "turn.json"
        self.a = self.project / "A.txt"
        self.b = self.project / "B.txt"

    def prepare(self):
        self.a.write_text("original A\n")
        self.b.write_text("original B\n")
        capture = changes.capture(self.project, self.stage / "base")
        result = self.stage / "result"
        result.mkdir()
        for path in (self.a, self.b):
            (result / path.name).write_text(f"edited {path.stem}\n")
        self.turn = {
            "project": str(self.project),
            "files": changes.summary(self.stage),
            "branch": capture["branch"],
            "merge": "preview",
            "written": [],
            "conflicts": [],
            "mergeError": "",
            "_batches": {},
        }
        changes.compact(self.stage)
        self.persist()

    def persist(self):
        self.saved.write_text(json.dumps(self.turn))
        snap = json.loads(self.saved.read_text())
        # Every individual write, including the one right before an exception,
        # must expose exactly the paths still covered by an applied batch.
        expected = {
            name
            for group in snap["_batches"].values()
            if group["status"] == "applied"
            for name in group["changed"]
        }
        self.assertEqual(snap["written"], sorted(expected))

    def restart(self):
        self.turn = json.loads(self.saved.read_text())

    def execute(self, undo=False, persist=None):
        workflow.apply_changes(self.stage, self.turn, persist or self.persist, undo)

    def check(self, status, written, conflicts=()):
        self.assertEqual(self.turn["merge"], status)
        self.assertEqual(self.turn["written"], list(written))
        self.assertEqual(self.turn["conflicts"], list(conflicts))
        self.assertEqual(json.loads(self.saved.read_text()), self.turn)

    def two_batches(self):
        self.prepare()
        self.a.write_text("local A\n")
        self.execute()
        self.check("partial", ["B.txt"], ["A.txt"])
        self.a.write_text("original A\n")
        self.execute()
        self.check("applied", ["A.txt", "B.txt"])

    def test_second_undo_fails_first_stays_reverted_after_restart(self):
        self.two_batches()
        real = changes.undo_subset

        def interrupt(root, stage, branch, key):
            if key == workflow.key_for(["B.txt"]):
                self.check("partial", ["B.txt"])
                raise OSError("second batch unavailable")
            return real(root, stage, branch, key)

        with (
            patch.object(changes, "undo_subset", side_effect=interrupt),
            self.assertRaisesRegex(OSError, "second batch"),
        ):
            self.execute(undo=True)
        self.restart()
        self.check("undoConflict", ["B.txt"])
        self.assertIn("second batch", self.turn["mergeError"])
        self.assertEqual(self.a.read_text(), "original A\n")
        self.assertEqual(self.b.read_text(), "edited B\n")
        self.a.write_text("local change after undo\n")
        with patch.object(changes, "undo_subset", wraps=real) as undo:
            self.execute(undo=True)
        self.assertEqual(undo.call_count, 1)
        self.check("reverted", [])
        self.assertEqual(self.turn["mergeError"], "")
        self.assertEqual(self.a.read_text(), "local change after undo\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_undo_conflict_survives_a_subsequent_io_error(self):
        self.two_batches()
        self.a.write_text("local A after merge\n")
        real = changes.undo_subset

        def fail_b(root, stage, branch, key):
            if key == workflow.key_for(["B.txt"]):
                self.check("undoConflict", ["A.txt", "B.txt"], ["A.txt"])
                raise OSError("disk not ready")
            return real(root, stage, branch, key)

        with (
            patch.object(changes, "undo_subset", side_effect=fail_b),
            self.assertRaises(OSError),
        ):
            self.execute(undo=True)
        self.restart()
        self.check("undoConflict", ["A.txt", "B.txt"], ["A.txt"])
        self.assertIn("disk not ready", self.turn["mergeError"])
        self.assertEqual(self.a.read_text(), "local A after merge\n")
        self.assertEqual(self.b.read_text(), "edited B\n")

    def test_apply_failure_keeps_prior_success_without_phantom_conflicts(self):
        self.prepare()
        self.a.write_text("local A\n")
        self.execute()
        self.a.write_text("original A\n")
        with (
            patch.object(changes, "integrate_subset", side_effect=OSError("busy")),
            self.assertRaises(OSError),
        ):
            self.execute()
        self.restart()
        self.check("partial", ["B.txt"])
        self.assertEqual(self.turn["mergeError"], "busy")
        self.assertEqual(self.a.read_text(), "original A\n")
        self.b.write_text("later local B\n")
        self.execute()
        self.check("applied", ["A.txt", "B.txt"])
        self.assertEqual(self.turn["mergeError"], "")
        self.assertEqual(self.a.read_text(), "edited A\n")
        self.assertEqual(self.b.read_text(), "later local B\n")

    def test_crash_after_narrowed_write_recovers_exact_subset_for_undo(self):
        self.prepare()
        self.a.write_text("local A\n")
        real = changes.integrate_subset

        def crash(*args):
            result = real(*args)
            if result["status"] == "applied":
                raise Interrupted()
            return result

        with (
            patch.object(changes, "integrate_subset", side_effect=crash),
            self.assertRaises(Interrupted),
        ):
            self.execute()
        self.assertEqual(self.b.read_text(), "edited B\n")
        self.restart()
        self.check("conflict", [], ["A.txt"])
        # The exact batch must also survive a failed recovery attempt while
        # the user's workspace is on a different branch.
        moved = {"status": "conflict", "conflicts": [], "reason": "branch_changed"}
        with patch.object(changes, "integrate_subset", return_value=moved):
            self.execute()
        self.restart()
        self.check("conflict", [], ["A.txt", "B.txt"])
        # A retry of the original full batch would now conclude that B was
        # already present, losing the only undo record for that file.
        self.a.write_text("original A\n")
        self.execute()
        self.check("applied", ["A.txt", "B.txt"])
        self.restart()
        self.execute(undo=True)
        self.check("reverted", [])
        self.assertEqual(self.a.read_text(), "original A\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_crash_after_undo_replays_journal_without_overwriting_later_edits(self):
        self.two_batches()
        real = changes.undo_subset

        def crash(*args):
            real(*args)
            raise Interrupted()

        with (
            patch.object(changes, "undo_subset", side_effect=crash),
            self.assertRaises(Interrupted),
        ):
            self.execute(undo=True)
        self.assertEqual(self.a.read_text(), "original A\n")
        self.a.write_text("local A after crash\n")
        self.restart()
        self.execute(undo=True)
        self.check("reverted", [])
        self.assertEqual(self.a.read_text(), "local A after crash\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def interrupt_second_apply(self, *, written):
        self.prepare()
        self.a.write_text("local A\n")
        self.execute()
        self.check("partial", ["B.txt"], ["A.txt"])
        self.a.write_text("original A\n")
        real = changes.integrate_subset

        def interrupt(*args):
            if written:
                self.assertEqual(real(*args)["status"], "applied")
            raise OSError("interrupted second batch")

        with (
            patch.object(changes, "integrate_subset", side_effect=interrupt),
            self.assertRaisesRegex(OSError, "interrupted second batch"),
        ):
            self.execute()
        self.restart()
        self.check("partial", ["B.txt"])
        self.assertEqual(self.turn["_applying"], ["A.txt"])

    def test_direct_undo_after_interrupted_retry_reverses_unrecorded_batch(self):
        self.interrupt_second_apply(written=True)
        self.assertEqual(self.a.read_text(), "edited A\n")
        self.execute(undo=True)
        self.check("reverted", [])
        self.assertNotIn("_applying", self.turn)
        self.assertEqual(self.a.read_text(), "original A\n")
        self.assertEqual(self.b.read_text(), "original B\n")
        self.execute()
        self.check("applied", ["A.txt", "B.txt"])

    def test_direct_undo_does_not_start_an_unwritten_retry(self):
        self.interrupt_second_apply(written=False)
        self.a.write_text("later edit\n")
        with patch.object(changes, "integrate_subset") as apply:
            self.execute(undo=True)
            apply.assert_not_called()
        self.check("reverted", [])
        self.assertNotIn("_applying", self.turn)
        self.assertEqual(self.a.read_text(), "later edit\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_undo_does_not_claim_a_local_edit_matching_an_unconfirmed_patch(self):
        self.prepare()
        self.a.write_text("local A\n")
        self.execute()
        self.a.write_text("original A\n")
        with patch.object(changes.mergekit, "_write_patch", side_effect=Interrupted), self.assertRaises(Interrupted):
            self.execute()
        self.restart()
        self.a.write_text("edited A\n")
        self.execute(undo=True)
        self.check("undoConflict", ["B.txt"], ["A.txt"])
        self.assertIn("无法确认", self.turn["mergeError"])
        self.assertEqual(self.a.read_text(), "edited A\n")
        self.assertEqual(self.b.read_text(), "edited B\n")
        # Once the ambiguous file is restored, the confirmed batch is reversible.
        self.a.write_text("original A\n")
        self.execute(undo=True)
        self.check("reverted", [])
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_undo_conflict_on_interrupted_retry_preserves_key_for_restart(self):
        self.interrupt_second_apply(written=True)
        self.a.write_text("new local A\n")
        self.execute(undo=True)
        self.restart()
        self.check("undoConflict", ["B.txt"], ["A.txt"])
        self.assertEqual(self.turn["_applying"], ["A.txt"])
        self.assertEqual(self.a.read_text(), "new local A\n")
        self.assertEqual(self.b.read_text(), "edited B\n")
        self.a.write_text("edited A\n")
        self.execute(undo=True)
        self.check("reverted", [])
        self.assertEqual(self.a.read_text(), "original A\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_transient_checkpoint_error_does_not_lose_changed_subset(self):
        self.prepare()
        self.a.write_text("edited A\n")
        failed = False

        def save_once():
            nonlocal failed
            if self.turn["_batches"] and not failed:
                failed = True
                raise OSError("checkpoint interrupted")
            self.persist()

        with self.assertRaisesRegex(OSError, "checkpoint interrupted"):
            self.execute(persist=save_once)
        self.restart()
        self.check("applied", ["B.txt"])
        self.assertIn("checkpoint interrupted", self.turn["mergeError"])
        self.execute(undo=True)
        self.check("reverted", [])
        self.assertEqual(self.a.read_text(), "edited A\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_failing_before_any_write_preserves_retryable_preview(self):
        self.prepare()
        with (
            patch.object(changes, "integrate_subset", side_effect=OSError("offline")),
            self.assertRaises(OSError),
        ):
            self.execute()
        self.restart()
        self.check("preview", [])
        self.assertEqual(self.turn["mergeError"], "offline")
        self.execute()
        self.check("applied", ["A.txt", "B.txt"])
        self.assertEqual(self.turn["mergeError"], "")

    def test_intent_must_reach_disk_before_the_worktree_changes(self):
        self.prepare()

        def unavailable():
            raise OSError("out of space")

        with patch.object(changes, "integrate_subset") as apply:
            with self.assertRaisesRegex(OSError, "out of space"):
                self.execute(persist=unavailable)
            apply.assert_not_called()
        self.assertEqual(self.turn["merge"], "preview")
        self.assertEqual(self.turn["written"], [])
        self.restart()
        self.check("preview", [])
        self.assertEqual(self.a.read_text(), "original A\n")
        self.assertEqual(self.b.read_text(), "original B\n")

    def test_repeated_apply_never_claims_matching_local_content(self):
        self.prepare()
        self.a.write_text("edited A\n")
        self.b.write_text("edited B\n")
        self.execute()
        self.check("unchanged", [])
        self.restart()
        self.b.write_text("my own B\n")
        with patch.object(changes, "integrate_subset") as apply:
            self.execute()
            apply.assert_not_called()
        self.check("unchanged", [])
        self.assertEqual(self.b.read_text(), "my own B\n")

    def prepare_staged(self):
        git = changes.mergekit._git
        git(self.project, "init", "-q", "-b", "main")
        self.a.write_bytes(b"staged A\r\n")
        self.b.write_bytes(b"staged B\x00\xff")
        git(self.project, "add", "--", self.a.name, self.b.name)
        self.index = self.project / ".git/index"
        self.staged = self.index.read_bytes()
        self.prepare()  # Both saved worktree versions differ from the index.
        (self.project / "草稿.bin").write_bytes(b"\xff\x00\r\n")
        self.check_disk(b"original A\n", b"original B\n")

    def check_disk(self, a, b):
        self.assertEqual(self.index.read_bytes(), self.staged)
        self.assertEqual(
            {p.name: p.read_bytes() for p in self.project.iterdir() if p.name != ".git"},
            {"A.txt": a, "B.txt": b, "草稿.bin": b"\xff\x00\r\n"},
        )

    def test_editor_saves_and_stages_during_apply_only_clean_file_is_undone(self):
        self.prepare_staged()
        save = changes.mergekit._save
        local = b"editor draft\x00\xff\r\n"

        def edit_after_intent(store, name, record):
            save(store, name, record)
            if name == "pending.json" and self.a.name in record["changed"]:
                self.check_disk(b"original A\n", b"original B\n")
                self.a.write_bytes(b"staged during merge\r\n")
                changes.mergekit._git(self.project, "add", "--", self.a.name)
                self.staged = self.index.read_bytes()
                self.a.write_bytes(local)

        with patch.object(changes.mergekit, "_save", side_effect=edit_after_intent):
            self.execute()
        self.check("partial", ["B.txt"], ["A.txt"])
        self.check_disk(local, b"edited B\n")
        self.restart()
        self.execute(undo=True)
        self.check("reverted", [])
        self.check_disk(local, b"original B\n")

    def test_partial_patch_in_each_direction_restarts_without_clobbering_edits(self):
        self.prepare_staged()

        def fail_after_a(undo):
            def write_one(*args):
                self.a.write_bytes(b"original A\n" if undo else b"edited A\n")
                raise OSError("cannot write B")

            with (
                patch.object(changes.mergekit, "_write_patch", side_effect=write_one),
                self.assertRaisesRegex(OSError, "cannot write B"),
            ):
                self.execute(undo=undo)
            self.restart()
            self.assertIn("cannot write B", self.turn["mergeError"])
            self.assertNotIn(self.turn["merge"], ("applied", "reverted"))

        fail_after_a(undo=False)
        self.check_disk(b"edited A\n", b"original B\n")
        # Undo must not finish the forward patch or claim unconfirmed bytes.
        self.execute(undo=True)
        self.check_disk(b"edited A\n", b"original B\n")
        self.assertTrue(self.turn["conflicts"])
        self.restart()
        self.execute()
        self.check("applied", ["A.txt", "B.txt"])
        self.check_disk(b"edited A\n", b"edited B\n")

        fail_after_a(undo=True)
        self.check_disk(b"original A\n", b"edited B\n")
        self.b.write_bytes(b"local during restart\xff\x00")
        with self.assertRaises(RuntimeError):
            self.execute(undo=True)
        self.restart()
        self.assertEqual(self.turn["merge"], "undoConflict")
        self.check_disk(b"original A\n", b"local during restart\xff\x00")

        self.b.write_bytes(b"edited B\n")
        self.execute(undo=True)
        self.check("reverted", [])
        self.check_disk(b"original A\n", b"original B\n")
        self.b.write_bytes(b"after undo\r\n")
        self.restart()
        with patch.object(changes, "undo_subset") as undo:
            self.execute(undo=True)
            undo.assert_not_called()
        self.check("reverted", [])
        self.check_disk(b"original A\n", b"after undo\r\n")


if __name__ == "__main__":
    unittest.main()
