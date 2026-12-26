"""Offline regression tests. All repositories and working files are temporary."""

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
