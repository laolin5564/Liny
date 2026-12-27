"""Offline snapshots of synthetic worktrees. No provider, model or transport."""

import json
import os
import stat
import sys
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import changes
import mergekit as mk

TRACKING = (
    sys.platform == "darwin" and hasattr(os, "chflags") and hasattr(stat, "UF_TRACKED")
)


def mark_document(path):
    flags = path.lstat().st_flags
    if not flags & stat.UF_TRACKED:
        os.chflags(path, flags | stat.UF_TRACKED)


class ParallelSnapshotTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="MiniCode 并发快照 ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.a = self.home / "A"
        self.b = self.home / "B"
        for p in (self.a, self.b):
            p.mkdir()
            (p / "sum.txt").write_text(p.name + "\n")
        self.base = self.home / "runs" / "0" / "base"

    def parallel(self, *, track):
        # The first pair must overlap, while the two snapshots of B must both
        # complete without sharing a destination or modifying their worktree.
        barrier = threading.Barrier(2, timeout=8)
        entered = set()
        lock = threading.Lock()
        copy = mk._copy

        def overlap(source, target, mode):
            copy(source, target, mode)
            with lock:
                first = source not in entered
                entered.add(source)
            if first:
                barrier.wait()
                if track:
                    mark_document(source)

        projects = (self.a, self.b, self.b)
        bases = [self.home / "runs" / str(i) / "base" for i in range(len(projects))]
        with patch.object(mk, "_copy", overlap), ThreadPoolExecutor(
            max_workers=3
        ) as pool:
            results = list(pool.map(changes.capture, projects, bases))
        for project, base, report in zip(projects, bases, results, strict=True):
            self.assertEqual(report, {"files": 1, "bytes": 2, "branch": ""})
            self.assertEqual((base / "sum.txt").read_text(), project.name + "\n")
            self.assertFalse((project / "sum.txt").samefile(base / "sum.txt"))
            stored = json.loads((base.parent / "capture.json").read_bytes())
            self.assertEqual(stored["root"], str(project))
            self.assertEqual(list(project.iterdir()), [project / "sum.txt"])

    def test_independent_siblings_and_repeated_project(self):
        self.parallel(track=False)

    @unittest.skipUnless(TRACKING, "Requires Darwin document tracking flags")
    def test_concurrent_document_tracking_is_not_a_content_edit(self):
        self.parallel(track=True)

    def reject_during_copy(self, modify):
        copy = mk._copy

        def racing(source, target, mode):
            copy(source, target, mode)
            modify(source)

        with patch.object(mk, "_copy", racing), self.assertRaisesRegex(
            RuntimeError, "项目有变化"
        ):
            changes.capture(self.a, self.base)
        self.assertFalse(self.base.exists())
        self.assertFalse((self.base.parent / "capture.json").exists())

    def test_regular_rewrite_is_rejected(self):
        self.reject_during_copy(lambda path: path.write_text("changed\n"))

    def test_replacement_same_size_and_mtime_is_rejected(self):
        def replace(path):
            stamp = path.lstat()
            other = path.with_name("replacement")
            other.write_text("A\n")
            os.utime(other, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            other.replace(path)

        self.reject_during_copy(replace)

    def test_same_size_edit_with_restored_mtime_is_rejected(self):
        def rewrite(path):
            stamp = path.lstat()
            path.write_text("X\n")
            os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            if TRACKING:
                mark_document(path)

        self.reject_during_copy(rewrite)

    def test_changed_executable_bit_is_rejected(self):
        def executable(path):
            path.chmod(0o755)
            if TRACKING:
                mark_document(path)

        self.reject_during_copy(executable)

    def test_added_path_is_rejected(self):
        self.reject_during_copy(lambda path: path.with_name("added").write_text("new"))

    def test_nested_repository_appearing_during_copy_is_rejected(self):
        folder = self.a / "src" / "view"
        folder.mkdir(parents=True)
        for i in range(3):
            (folder / f"{i}.txt").write_text(str(i))
        self.reject_during_copy(
            lambda _: (folder.parent / ".git").mkdir(exist_ok=True)
        )

    def test_successive_captures_do_not_share_source_or_each_other(self):
        original = self.a / "sum.txt"
        stamp = original.stat()
        changes.capture(self.a, self.base)
        original.write_text("Z\n")
        os.utime(original, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        second = self.base.parent.parent / "1/base"
        changes.capture(self.a, second)
        self.assertEqual((self.base / "sum.txt").read_text(), "A\n")
        self.assertEqual((second / "sum.txt").read_text(), "Z\n")
        (second / "sum.txt").write_text("new\n")
        self.assertEqual(original.read_text(), "Z\n")
        self.assertEqual((self.base / "sum.txt").read_text(), "A\n")

    def test_bulk_copy_failure_cleans_scratch_and_allows_fresh_retry(self):
        folder = self.a / "src" / "nested"
        folder.mkdir(parents=True)
        for i in range(300):
            (folder / f"{i:03d}").write_text(str(i))
        copy = mk._copy

        def interrupt(source, target, mode):
            if source.name == "001":
                raise OSError("copy interrupted")
            copy(source, target, mode)

        with patch.object(mk, "_copy", interrupt), self.assertRaisesRegex(
            OSError, "copy interrupted"
        ):
            changes.capture(self.a, self.base)
        self.assertEqual(list(self.base.parent.iterdir()), [])
        (folder / "001").write_text("new")
        report = changes.capture(self.a, self.base)
        self.assertEqual(report["files"], 301)
        for source in folder.iterdir():
            target = self.base / "src" / "nested" / source.name
            self.assertEqual(target.read_bytes(), source.read_bytes())
            self.assertFalse(target.samefile(source))

    def test_branch_change_is_rejected(self):
        mk._git(self.a, "init", "--template=", "-q")
        self.reject_during_copy(
            lambda _: mk._git(self.a, "symbolic-ref", "HEAD", "refs/heads/changed")
        )

    @unittest.skipUnless(TRACKING, "Requires Darwin document tracking flags")
    def test_unrelated_flag_change_is_rejected(self):
        def flag(path):
            os.chflags(path, path.lstat().st_flags | stat.UF_NODUMP | stat.UF_TRACKED)

        self.reject_during_copy(flag)

    @unittest.skipUnless(TRACKING, "Requires Darwin document tracking flags")
    def test_edit_during_document_content_recheck_is_rejected(self):
        compare = mk._different

        def race(left, right):
            result = compare(left, right)
            (self.a / "sum.txt").write_text("later\n")
            return result

        with patch.object(mk, "_different", race):
            self.reject_during_copy(mark_document)


if __name__ == "__main__":
    unittest.main()
