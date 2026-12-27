"""Offline regression tests. All repositories and working files are temporary."""

import os
import shutil
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mergekit as m


class MergeKitTest(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(prefix="MiniCode 测试 ")
        self.addCleanup(folder.cleanup)
        self.tmp = Path(folder.name)
        self.root = self.tmp / "项目"
        self.root.mkdir()
        self.base = self.tmp / "基线"
        self.other = self.tmp / "远端"
        self.store = self.tmp / "记录"

    def git(self, *args):
        return m._git(self.root, *args).stdout

    def write(self, name, content):
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content)
        return p

    def snapshot(self):
        m.capture(self.root, self.base)
        shutil.copytree(self.base, self.other, symlinks=True)

    def apply(self):
        return m.integrate(self.root, self.base, self.other, self.store)

    def revert(self):
        return m.undo(self.root, self.store)

    def test_linked_worktree_merge_and_undo_leave_primary_alone(self):
        self.git("init", "-q", "-b", "main")
        source = self.write("src/page.txt", "v1\n")
        self.git("add", ".")
        self.git("commit", "-qm", "seed")
        source.write_text("only on main\n")
        self.git("add", ".")
        primary_index = self.root / ".git/index"
        original_index = primary_index.read_bytes()
        linked = self.tmp / "并行 开发"
        self.git("worktree", "add", "-q", "-b", "feature/page", str(linked))
        self.root = linked
        metadata = (linked / ".git").read_text()
        self.assertEqual(m.branch(linked), "feature/page")
        self.snapshot()
        self.assertFalse((self.base / ".git").exists())
        (self.other / "src/page.txt").write_text("changed\n")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual((linked / "src/page.txt").read_text(), "changed\n")
        self.assertEqual(source.read_text(), "only on main\n")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual((linked / "src/page.txt").read_text(), "v1\n")
        self.assertEqual((linked / ".git").read_text(), metadata)
        self.assertEqual(primary_index.read_bytes(), original_index)
        self.assertEqual(source.read_text(), "only on main\n")

    def test_git_dirty_binary_executable_and_index(self):
        self.git("init", "-q")
        self.write(".gitignore", "ignored-*\n")
        secret = self.write(".env.local", "do-not-send")
        tracked = self.write("ignored-tracked", "keep tracked")
        f = self.write("中文 空格.txt", "old\n")
        missing = self.write("missing", "before\n")
        deleted = self.write("deleted", "deleted\n")
        self.git("add", "-f", ".")
        self.git("commit", "-qm", "seed")
        f.write_text("stage\n")
        self.git("add", ".")
        index = (self.root / ".git/index").read_bytes()
        f.write_text("work\n")
        missing.unlink()
        self.write("ignored-untracked", "do not send")
        untracked = self.write("not-yet", "untracked")
        self.snapshot()
        self.assertEqual((self.base / f.name).read_text(), "work\n")
        self.assertEqual((self.base / tracked.name).read_text(), "keep tracked")
        self.assertEqual((self.base / untracked.name).read_text(), "untracked")
        self.assertFalse((self.base / missing.name).exists())
        self.assertFalse((self.base / "ignored-untracked").exists())
        self.assertFalse((self.base / ".git").exists())
        self.assertFalse((self.base / secret.name).exists())
        (self.other / f.name).write_text("edited\n")
        (self.other / deleted.name).unlink()
        (self.other / tracked.name).write_text("tracked edit")
        (self.other / "new bytes").write_bytes(b"\x00\x01\x02")
        (self.other / "run").write_bytes(b"#!/bin/sh\ntrue\n")
        (self.other / "run").chmod(0o755)
        (self.other / secret.name).write_text("do-not-write")
        report = self.apply()
        self.assertEqual(report["status"], "applied")
        self.assertEqual(f.read_text(), "edited\n")
        self.assertEqual((self.root / "new bytes").read_bytes(), b"\x00\x01\x02")
        self.assertTrue((self.root / "run").stat().st_mode & 0o111)
        self.assertEqual(tracked.read_text(), "tracked edit")
        self.assertEqual(secret.read_text(), "do-not-send")
        self.assertFalse(deleted.exists())
        self.assertFalse(missing.exists())
        self.assertEqual(index, (self.root / ".git/index").read_bytes())
        self.assertEqual(self.apply(), report)
        undone = self.revert()
        self.assertEqual(undone["status"], "reverted")
        self.assertEqual(undone, self.revert())
        self.assertEqual(f.read_text(), "work\n")
        self.assertEqual(index, (self.root / ".git/index").read_bytes())
        self.assertFalse((self.root / "new bytes").exists())
        self.assertTrue(deleted.exists())
        self.assertFalse(missing.exists())

    def test_local_modes_survive_writeback_and_undo(self):
        marked = self.write("private.txt", "before")
        marked.chmod(0o640)
        runner = self.write("runner", "before")
        runner.chmod(0o750)
        deleted = self.write("deleted", "before")
        deleted.chmod(0o600)
        self.snapshot()
        (self.other / "private.txt").write_text("after")
        (self.other / "runner").write_text("after")
        (self.other / "deleted").unlink()
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(marked.stat().st_mode & 0o777, 0o640)
        self.assertEqual(runner.stat().st_mode & 0o777, 0o750)
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(marked.stat().st_mode & 0o777, 0o640)
        self.assertEqual(runner.stat().st_mode & 0o777, 0o750)
        self.assertEqual(deleted.stat().st_mode & 0o777, 0o600)

    def test_parallel_apply_selective_undo(self):
        self.git("init", "-q")
        f = self.write("common", "".join(f"line {n}\n" for n in range(40)))
        self.snapshot()
        second = self.tmp / "second"
        second_store = self.tmp / "second-store"
        shutil.copytree(self.base, second)
        for path, n in [(self.other, 1), (second, 17), (self.root, 33)]:
            p = path / f.name
            p.write_text(p.read_text().replace(f"line {n}\n", f"edit {n}\n"))
        with ThreadPoolExecutor(max_workers=2) as ex:
            a = ex.submit(self.apply)
            b = ex.submit(m.integrate, self.root, self.base, second, second_store)
            for task in (a, b):
                self.assertEqual(task.result()["status"], "applied")
        for n in (1, 17, 33):
            self.assertIn(f"edit {n}\n", f.read_text())
        f.write_text(f.read_text().replace("line 28\n", "user after\n"))
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertIn("line 1\n", f.read_text())
        self.assertIn("edit 17\n", f.read_text())
        self.assertIn("edit 33\n", f.read_text())
        self.assertIn("user after\n", f.read_text())

    def test_conflict_atomic_retry_and_undo_conflict(self):
        f = self.write("中文 空格.txt", "initial\n")
        self.snapshot()
        (self.other / f.name).write_text("remote\n")
        (self.other / "new").write_text("remote\n")
        f.write_text("local\n")
        info = self.apply()
        self.assertEqual(info["status"], "conflict")
        self.assertIn(f.name, info["conflicts"])
        self.assertFalse((self.root / "new").exists())
        self.assertEqual(f.read_text(), "local\n")
        f.write_text("initial\n")
        self.assertEqual(self.apply()["status"], "applied")
        f.write_text("local2\n")
        self.assertEqual(self.revert()["status"], "conflict")
        self.assertEqual(f.read_text(), "local2\n")
        self.assertTrue((self.root / "new").exists())

    def test_non_git_selection_and_links(self):
        self.write(".gitignore", "*.omit\n")
        f = self.write("src/code.py", "one\n")
        self.write("skip.omit", "skip")
        self.write("node_modules/dep/code.py", "hidden")
        self.write(".env", "private")
        self.write("ssh/id_rsa", "private")
        self.write("secret.pem", "private")
        (self.root / "external").symlink_to(self.tmp)
        (self.root / "local").symlink_to("src/code.py")
        self.snapshot()
        self.assertEqual(
            {p.name for p in self.base.iterdir()}, {"src", "local", ".gitignore"}
        )
        self.assertTrue((self.base / "local").is_symlink())
        (self.other / "src/code.py").write_text("two\n")
        (self.other / "new.omit").write_text("ignored")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.read_text(), "two\n")
        self.assertFalse((self.root / "new.omit").exists())
        self.assertEqual((self.root / "local").read_text(), "two\n")

    def test_link_to_build_script_is_preserved_through_capture_apply_and_undo(self):
        self.write("bin/build", "script")
        self.write("build/out", "artifact")
        (self.root / "run").symlink_to("bin/build")
        (self.root / "out").symlink_to("build")
        (self.root / "artifact").symlink_to("build/out")
        self.snapshot()
        self.assertTrue((self.base / "run").is_symlink())
        self.assertFalse((self.base / "out").is_symlink())
        self.assertFalse((self.base / "artifact").is_symlink())
        (self.other / "run").unlink()
        (self.other / "run").symlink_to("bin/target")
        (self.other / "bin/target").write_text("new")
        (self.other / "alias").symlink_to("bin/build")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual((self.root / "alias").read_text(), "script")
        self.assertEqual((self.root / "run").read_text(), "new")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual((self.root / "run").read_text(), "script")
        self.assertFalse((self.root / "alias").is_symlink())

    def test_build_scripts_are_files_not_generated_directories(self):
        self.git("init", "-q")
        script = self.write("bin/build", "before\n")
        script.chmod(0o755)
        self.write("build/compiled.o", "generated")
        self.write("sub/Target/generated", "generated")
        self.write(".gitignore", "bin/build\n")
        self.git("add", "-f", ".")
        index = (self.root / ".git/index").read_bytes()
        self.write("target", "standalone\n")
        self.write("sub/dist/cache", "generated")
        self.snapshot()
        self.assertEqual((self.base / "bin/build").read_text(), "before\n")
        self.assertTrue((self.base / "bin/build").stat().st_mode & 0o100)
        self.assertEqual((self.base / "target").read_text(), "standalone\n")
        self.assertFalse((self.base / "build").exists())
        self.assertFalse((self.base / "sub").exists())
        (self.other / "bin/build").write_text("after\n")
        (self.other / "dist").write_text("release\n")
        self.assertEqual(self.apply()["changed"], ["bin/build", "dist"])
        self.assertEqual(script.read_text(), "after\n")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(script.read_text(), "before\n")
        self.assertEqual((self.root / ".git/index").read_bytes(), index)

    def test_first_preview_checks_bytes_even_when_metadata_matches(self):
        self.write("src/a", "111\n")
        self.write("src/b", "222\n")
        self.snapshot()
        edited = self.other / "src/a"
        original = (self.base / "src/a").stat()
        edited.write_text("999\n")
        os.utime(edited, ns=(original.st_atime_ns, original.st_mtime_ns))
        self.assertEqual(edited.stat().st_mtime_ns, original.st_mtime_ns)
        files = m.preview(self.base, self.other, self.store)
        self.assertEqual([f["path"] for f in files], ["src/a"])
        self.assertEqual((self.base / "src/a").read_text(), "111\n")
        self.assertEqual((self.root / "src/a").read_text(), "111\n")

    def test_retry_does_not_reuse_stale_scratch_index(self):
        self.write(".gitignore", "*.ignored\n")
        self.write("same", "unchanged\n")
        self.snapshot()
        (self.other / "private.ignored").write_text("ignored\n")
        with m._storage(self.store) as (_, repo):
            m._tree(repo, self.other, {"private.ignored"})
        self.assertEqual(m.preview(self.base, self.other, self.store), [])
        with m._storage(self.store) as (_, repo):
            for ref in ("refs/minicode/base", "refs/minicode/result"):
                self.assertEqual(m._entries(self.store, repo, ref), {})

    def test_empty_and_unchanged(self):
        self.snapshot()
        self.assertEqual(
            self.apply(), {"status": "unchanged", "changed": [], "conflicts": []}
        )
        self.assertEqual(self.revert()["status"], "unchanged")

    def test_rename_and_literal_path(self):
        p = self.write("a*.txt", "one\n")
        self.write("abc.txt", "unrelated\n")
        self.snapshot()
        (self.other / p.name).rename(self.other / "[:]?\nname")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual((self.root / "[:]?\nname").read_text(), "one\n")
        self.assertFalse(p.exists())
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(p.read_text(), "one\n")

    @staticmethod
    def _calls(letters):
        return "".join(f"call_{letter}()\n" for letter in letters)

    def test_containment_respects_deletions_order_and_duplicate_counts(self):
        def includes(old, inner, outer):
            return m._includes(
                *(self._calls(s).encode().splitlines(True) for s in (old, inner, outer))
            )

        self.assertFalse(includes("AB", "A", "BA"))
        self.assertFalse(includes("ABC", "BCA", "CBA"))
        self.assertFalse(includes("AAB", "AB", "BAA"))
        self.assertTrue(includes("ABC", "BCA", "BCDA"))
        self.assertTrue(includes("ABC", "AC", "C"))
        self.assertTrue(includes("AB", "ABC", "ABCD"))

    def test_moved_lines_in_one_or_two_conflicts_stay_in_conflict(self):
        self.git("init", "-q", "-b", "main")
        a = self.write("single", self._calls("AB"))
        b = self.write("multiple", self._calls("ABC"))
        self.git("add", ".")
        index = self.root / ".git/index"
        staged = index.read_bytes()
        self.snapshot()
        a.write_text(self._calls("A"))
        b.write_text(self._calls("BCA"))
        (self.other / a.name).write_text(self._calls("BA"))
        (self.other / b.name).write_text(self._calls("CBA"))
        (self.other / "unrelated").write_text("member output\n")
        report = self.apply()
        self.assertEqual(report["reason"], "content")
        self.assertEqual(report["conflicts"], ["multiple", "single"])
        self.assertEqual(a.read_text(), self._calls("A"))
        self.assertEqual(b.read_text(), self._calls("BCA"))
        self.assertFalse((self.root / "unrelated").exists())
        self.assertEqual(index.read_bytes(), staged)

    def test_undo_reordering_keeps_a_subsequent_deletion(self):
        f = self.settle(self._calls("BA"), self._calls("BA"), self._calls("AB"))
        self.assertEqual(self.apply()["status"], "applied")
        f.write_text(self._calls("A"))
        self.assertEqual(self.revert()["reason"], "content")
        self.assertEqual(f.read_text(), self._calls("A"))

    def test_bare_intent_cannot_claim_matching_partial_or_complete_user_edits(self):
        files = [self.write(name, "old\n") for name in ("a", "b")]
        self.snapshot()
        for f in files:
            (self.other / f.name).write_text("new\n")
        save = m._save

        def stop_after_intent(store, name, record):
            save(store, name, record)
            if name == "pending.json":
                raise OSError("interrupted before writing")

        with patch.object(m, "_save", side_effect=stop_after_intent), self.assertRaises(OSError):
            self.apply()
        for i, f in enumerate(files):
            f.write_text("new\n")
            self.assertEqual(self.apply()["reason"], "unconfirmed_write")
            self.assertEqual(self.revert()["reason"], "unconfirmed_write")
            self.assertEqual([p.read_text() for p in files], ["new\n", "new\n" if i else "old\n"])
        self.assertTrue((self.store / "pending.json").exists())
        self.assertFalse((self.store / "state.json").exists())

    def test_verified_receipt_survives_state_failure_and_later_editor_save(self):
        f = self.settle("old\nkeep\ntail\n", "old\nkeep\ntail\n", "new\nkeep\ntail\n")
        save = m._save

        def stop_before_state(store, name, record):
            if name == "state.json":
                raise OSError("interrupted after writing")
            save(store, name, record)

        with patch.object(m, "_save", side_effect=stop_before_state), self.assertRaises(OSError):
            self.apply()
        self.assertEqual(f.read_text(), "new\nkeep\ntail\n")
        f.write_text("new\nkeep\nuser\n")
        f.chmod(0o600)
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.read_text(), "new\nkeep\nuser\n")
        self.assertEqual(f.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(f.read_text(), "old\nkeep\nuser\n")
        self.assertEqual(f.stat().st_mode & 0o777, 0o600)

    def test_resume_rechecks_branch_and_permissions_before_writing(self):
        self.git("init", "-q", "-b", "main")
        a, b = (self.write(name, "old\n") for name in ("a", "b"))
        b.chmod(0o644)
        self.git("add", ".")
        index = self.root / ".git/index"
        staged = index.read_bytes()
        self.snapshot()
        for f in (a, b):
            (self.other / f.name).write_text("new\n")

        def apply():
            return m.integrate(self.root, self.base, self.other, self.store, expected="main")

        def interrupt(*args):
            a.write_text("new\n")
            raise OSError("interrupted after first file")

        with patch.object(m, "_write_patch", side_effect=interrupt), self.assertRaises(OSError):
            apply()
        make_patch = m._make_patch

        def change_branch(root, repo, path, *args):
            ok = make_patch(root, repo, path, *args)
            if path.name == "resume.patch":
                self.git("symbolic-ref", "HEAD", "refs/heads/other")
            return ok

        with patch.object(m, "_make_patch", side_effect=change_branch):
            self.assertEqual(apply()["reason"], "branch_changed")
        self.assertEqual(m.branch(self.root), "other")
        self.assertEqual((a.read_text(), b.read_text()), ("new\n", "old\n"))
        self.assertTrue((self.store / "pending.json").exists())
        self.git("symbolic-ref", "HEAD", "refs/heads/main")
        b.chmod(0o600)
        self.assertEqual(apply()["reason"], "unconfirmed_write")
        self.assertEqual(b.read_text(), "old\n")
        self.assertEqual(b.stat().st_mode & 0o777, 0o600)
        b.chmod(0o644)
        self.assertEqual(apply()["status"], "applied")
        self.assertEqual((a.read_text(), b.read_text()), ("new\n", "new\n"))
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual((a.read_text(), b.read_text()), ("old\n", "old\n"))
        self.assertEqual(index.read_bytes(), staged)

    def test_chmod_after_intent_survives_write_retry_and_undo(self):
        f = self.settle("old\n", "old\n", "new\n")
        f.chmod(0o644)
        save = m._save

        def editor_chmod(store, name, record):
            save(store, name, record)
            if name == "pending.json":
                f.chmod(0o600)

        with patch.object(m, "_save", side_effect=editor_chmod):
            self.assertEqual(self.apply()["reason"], "local_changes")
        self.assertEqual((f.read_text(), f.stat().st_mode & 0o777), ("old\n", 0o600))
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual((f.read_text(), f.stat().st_mode & 0o777), ("new\n", 0o600))
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual((f.read_text(), f.stat().st_mode & 0o777), ("old\n", 0o600))

    def test_move_from_a_conflict_into_a_clean_hunk_preserves_user_deletion(self):
        f = self.settle(self._calls("ABC"), self._calls("AC"), self._calls("CBA"))
        self.assertEqual(self.apply()["reason"], "content")
        self.assertEqual(f.read_text(), self._calls("AC"))

    def test_reverse_move_into_clean_hunk_does_not_restore_user_deletion(self):
        f = self.settle(self._calls("CBA"), self._calls("CBA"), self._calls("ABC"))
        self.assertEqual(self.apply()["status"], "applied")
        f.write_text(self._calls("AC"))
        self.assertEqual(self.revert()["reason"], "content")
        self.assertEqual(f.read_text(), self._calls("AC"))

    def test_rejected_git_apply_does_not_claim_a_concurrent_matching_edit(self):
        a, b = (self.write(n, "old\n") for n in ("a", "b"))
        self.snapshot()
        for f in (a, b):
            (self.other / f.name).write_text("new\n")
        git = m._git

        def save_before_real_git(root, *args, **kw):
            if args[:2] == ("apply", "--whitespace=nowarn"):
                a.write_text("new\n")
            return git(root, *args, **kw)

        with patch.object(m, "_git", side_effect=save_before_real_git), self.assertRaises(RuntimeError):
            self.apply()
        self.assertEqual((a.read_text(), b.read_text()), ("new\n", "old\n"))
        self.assertEqual(self.apply()["reason"], "unconfirmed_write")
        self.assertEqual(self.revert()["reason"], "unconfirmed_write")
        self.assertEqual((a.read_text(), b.read_text()), ("new\n", "old\n"))

    def test_permission_change_before_observing_partial_failure_is_preserved(self):
        a, b = (self.write(n, "old\n") for n in ("a", "b"))
        b.chmod(0o644)
        self.snapshot()
        for f in (a, b):
            (self.other / f.name).write_text("new\n")

        def interrupt(*args):
            a.write_text("new\n")
            b.chmod(0o600)
            raise OSError("interrupted after first file")

        with patch.object(m, "_write_patch", side_effect=interrupt), self.assertRaises(OSError):
            self.apply()
        self.assertEqual(self.apply()["reason"], "unconfirmed_write")
        self.assertEqual((a.read_text(), b.read_text()), ("new\n", "old\n"))
        self.assertEqual(b.stat().st_mode & 0o777, 0o600)

    def test_restart_keeps_user_recreation_after_a_partial_deletion(self):
        a = self.write("a", "old\n")
        b = self.write("b", "untouched\n")
        self.snapshot()
        (self.other / "a").unlink()
        (self.other / "b").write_text("new\n")

        def interrupt(*args):
            a.unlink()
            raise OSError("after deleting a")

        with patch.object(m, "_write_patch", side_effect=interrupt), self.assertRaises(OSError):
            self.apply()
        a.write_text("old\n")
        self.assertEqual(self.apply()["reason"], "unconfirmed_write")
        self.assertEqual((a.read_text(), b.read_text()), ("old\n", "untouched\n"))
        with self.assertRaises(m.UnappliedBatch):
            self.revert()
        self.assertEqual((a.read_text(), b.read_text()), ("old\n", "untouched\n"))

    def test_restart_keeps_user_deletion_after_a_partial_creation(self):
        b = self.write("b", "untouched\n")
        self.snapshot()
        (self.other / "a").write_text("new file\n")
        (self.other / "b").write_text("new\n")
        a = self.root / "a"

        def interrupt(*args):
            a.write_text("new file\n")
            raise OSError("after creating a")

        with patch.object(m, "_write_patch", side_effect=interrupt), self.assertRaises(OSError):
            self.apply()
        a.unlink()
        self.assertEqual(self.apply()["reason"], "unconfirmed_write")
        self.assertFalse(a.exists())
        self.assertEqual(b.read_text(), "untouched\n")

    def test_resume_does_not_widen_restricted_permissions_on_completed_file(self):
        a = self.write("a", "old\n")
        b = self.write("b", "old\n")
        a.chmod(0o644)
        self.snapshot()
        for path in (a, b):
            (self.other / path.name).write_text("new\n")

        def interrupt(*args):
            a.write_text("new\n")
            a.chmod(0o600)
            raise OSError("after writing a")

        with patch.object(m, "_write_patch", side_effect=interrupt), self.assertRaises(OSError):
            self.apply()
        self.assertEqual(self.apply()["reason"], "unconfirmed_write")
        self.assertEqual(self.revert()["reason"], "unconfirmed_write")
        self.assertEqual(a.stat().st_mode & 0o777, 0o600)
        self.assertEqual((a.read_text(), b.read_text()), ("new\n", "old\n"))

    def test_cross_hunk_move_of_a_short_call_keeps_local_deletion(self):
        a = self.settle("A()\nB()\nC()\n", "A()\nC()\n", "C()\nB()\nA()\n")
        self.assertEqual(self.apply()["reason"], "content")
        self.assertEqual(a.read_text(), "A()\nC()\n")

    def test_git_clean_move_does_not_undo_user_deletion(self):
        a = self.settle(self._calls("ABCD"), self._calls("ACD"), self._calls("ACDB"))
        self.assertEqual(self.apply()["reason"], "content")
        self.assertEqual(a.read_text(), self._calls("ACD"))

    def test_pending_journal_after_write(self):
        p = self.write("a", "before")
        self.snapshot()
        (self.other / p.name).write_text("after")
        real = m._save

        def crash_after_apply(store, name, record):
            if name == "state.json":
                raise OSError("interrupted")
            real(store, name, record)

        with (
            patch.object(m, "_save", side_effect=crash_after_apply),
            self.assertRaises(OSError),
        ):
            self.apply()
        self.assertEqual(p.read_text(), "after")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(p.read_text(), "before")

    def test_block_nested_destination(self):
        with self.assertRaises(ValueError):
            m.capture(self.root, self.root / "data")

    def test_external_link_replacing_regular_file_is_not_deletion(self):
        f = self.write("a", "original")
        self.snapshot()
        (self.other / f.name).unlink()
        (self.other / f.name).symlink_to(self.tmp / "external")
        self.assertEqual(self.apply()["status"], "conflict")
        self.assertEqual(f.read_text(), "original")

    def test_ignored_local_file_is_not_overwritten(self):
        self.write(".gitignore", "/private\n")
        f = self.write("private", "local")
        self.snapshot()
        (self.other / ".gitignore").write_text("")
        (self.other / f.name).write_text("remote")
        self.assertEqual(self.apply()["status"], "conflict")
        self.assertEqual(f.read_text(), "local")
        self.assertEqual((self.root / ".gitignore").read_text(), "/private\n")

    def test_drift_before_apply(self):
        f = self.write("a", "original")
        self.snapshot()
        (self.other / f.name).write_text("remote")
        real = m._git

        def drift(root, *args, **kw):
            if args[:2] == ("apply", "--check"):
                f.write_text("late edit")
            return real(root, *args, **kw)

        with patch.object(m, "_git", side_effect=drift):
            self.assertEqual(self.apply()["status"], "conflict")
        self.assertEqual(f.read_text(), "late edit")

    def test_subtree_and_crlf(self):
        self.git("init", "-q")
        outside = self.write("other.py", "outside")
        self.root = self.root / "src"
        self.write(".gitattributes", "* text=auto\n")
        f = self.write("demo", "keep\r\n")
        self.snapshot()
        self.assertFalse((self.base / outside.name).exists())
        (self.other / f.name).write_bytes(b"updated\r\n")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.read_bytes(), b"updated\r\n")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(f.read_bytes(), b"keep\r\n")

    def settle(self, base, local, remote, name="list.swift"):
        f = self.write(name, base)
        self.snapshot()
        (self.other / name).write_text(remote)
        f.write_text(local)
        return f

    def test_local_edit_that_already_contains_the_patch_is_kept(self):
        # Another task added its own entry next to the one this patch adds.
        base = "top\ncase balance\nmiddle\nkeep\nend\n"
        remote = "top\ncase balance\ncase dailyReport\nmiddle\nremote line\nend\n"
        local = "top\ncase balance\ncase retailDelivery\ncase dailyReport\ncase flows\nmiddle\nkeep\nend\n"
        f = self.settle(base, local, remote)
        self.assertEqual(self.apply()["status"], "applied")
        merged = local.replace("keep\n", "remote line\n")
        self.assertEqual(f.read_text(), merged)
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(f.read_text(), local)

    def test_patch_that_contains_the_local_edit_replaces_it(self):
        base = "one\ntwo\nthree\n"
        local = "one\nthree\n"
        f = self.settle(base, local, "one\nalpha()\nbeta()\n")
        f.chmod(0o755)
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.read_text(), "one\nalpha()\nbeta()\n")
        self.assertEqual(f.stat().st_mode & 0o777, 0o755)
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(f.read_text(), local)

    def test_matching_local_edit_needs_no_write(self):
        f = self.settle("a\nz\n", "a\nfirst()\nsecond()\nz\n", "a\nsecond()\nz\n")
        self.assertEqual(
            self.apply(), {"status": "unchanged", "changed": [], "conflicts": []}
        )
        self.assertEqual(f.read_text(), "a\nfirst()\nsecond()\nz\n")

    def test_edits_that_differ_stay_in_conflict(self):
        cases = {
            # Both sides rewrote the line, or added different entries.
            "rewrite": ("v 0.16\n", "v 0.19\n", "v 0.17\n"),
            "siblings": ("a\nz\n", "a\nretail()\nz\n", "a\ndaily()\nz\n"),
            # The same lines in another order are not the same edit.
            "order": ("a\nz\n", "a\nsecond()\nfirst()\nz\n", "a\nfirst()\nsecond()\nz\n"),
            # A closing brace alone also appears in unrelated code.
            "brace": ("a\nz\n", "a\nif ready {\n    start()\n}\nz\n", "a\n}\nz\n"),
            # Git's own markers must not be read as ours.
            "marker": ("a\nz\n", "a\n" + "<" * 48 + "\nnew()\nz\n", "a\nnew()\nz\n"),
            "no newline": ("a\nz", "a\nfirst()\nsecond()\nz", "a\nsecond()\nz"),
            # One region can be settled, the other cannot.
            "mixed": (
                "a\nb\nc\nd\ne\nf\ng\n",
                "a\nfirst()\nsecond()\nb\nc\nd\ne\nf\nlocal()\ng\n",
                "a\nsecond()\nb\nc\nd\ne\nf\nremote()\ng\n",
            ),
        }
        for label, (base, local, remote) in cases.items():
            with self.subTest(label):
                f = self.settle(base, local, remote, f"{label}.txt")
                info = self.apply()
                self.assertEqual(info["status"], "conflict")
                self.assertEqual(info["conflicts"], [f.name])
                self.assertEqual(f.read_text(), local)
                f.unlink()
                shutil.rmtree(self.base)
                shutil.rmtree(self.other)
                shutil.rmtree(self.store)

    def test_settled_file_is_written_once_the_real_conflict_is_set_aside(self):
        hard = self.write("hard.txt", "v1\n")
        soft = self.write("soft.txt", "a\nz\n")
        self.snapshot()
        (self.other / hard.name).write_text("v2\n")
        (self.other / soft.name).write_text("a\nfirst()\nsecond()\nz\n")
        (self.other / "new.txt").write_text("fresh\n")
        hard.write_text("v3\n")
        soft.write_text("a\nfirst()\nz\n")
        info = self.apply()
        self.assertEqual((info["status"], info["conflicts"]), ("conflict", [hard.name]))
        self.assertEqual(soft.read_text(), "a\nfirst()\nz\n")
        info = m.integrate(
            self.root, self.base, self.other, self.store,
            paths=["new.txt", soft.name], key="ab",
        )
        self.assertEqual(info["changed"], ["new.txt", soft.name])
        self.assertEqual(soft.read_text(), "a\nfirst()\nsecond()\nz\n")
        self.assertEqual(hard.read_text(), "v3\n")

    def test_undo_settles_a_later_edit_that_removed_part_of_the_patch(self):
        f = self.write("a.txt", "a\nz\n")
        self.snapshot()
        (self.other / f.name).write_text("a\nfirst()\nsecond()\nz\n")
        self.assertEqual(self.apply()["status"], "applied")
        f.write_text("a\nfirst()\nz\n")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(f.read_text(), "a\nz\n")

    def test_containment_compares_whole_edits(self):
        def lines(text):
            return [s.encode() + b"\n" for s in text.split()]

        self.assertTrue(m._includes(lines("a"), lines("a beta()"), lines("a beta() gamma()")))
        self.assertTrue(m._includes(lines("a b c"), lines("a c"), lines("c")))
        # A line the patch removed is still present on the other side.
        self.assertFalse(m._includes(lines("a b"), lines("a"), lines("a b gamma()")))
        self.assertFalse(m._includes(lines("a"), lines("a beta()"), lines("a gamma()")))
        big = [b"%d\n" % i for i in range(3000)]
        self.assertFalse(m._includes([], big, big + [b"extra\n"]))
