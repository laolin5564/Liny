"""Merge synthetic subagent results. Every file lives in a temporary directory."""

import os
import shutil
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import agent_merge as a
import mergekit as m


def tree(root):
    """All entries, including unexpected ones, with content and executable bit."""
    found = {}
    for path in root.rglob("*"):
        name = str(path.relative_to(root))
        if path.is_symlink():
            found[name] = ("link", os.readlink(path))
        elif path.is_file():
            found[name] = (bool(path.stat().st_mode & 0o100), path.read_bytes())
        else:
            found[name] = "dir"
    return found


class AgentMergeTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="Liny 子任务 ' ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.stage = self.home / "parent"
        self.original = self.stage / "original"
        self.original.mkdir(parents=True)
        self.base = self.stage / "base"
        self.children = []

    def write(self, name, data="original\n", root=None):
        path = (root or self.original) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data if isinstance(data, bytes) else data.encode())
        return path

    def child(self):
        """Create a successful child and return its editable result directory."""
        stage = self.home / f"child-{len(self.children)}"
        for name in ("base", "result"):
            shutil.copytree(self.original, stage / name, symlinks=True)
        (stage / "capture.json").write_text('{"root": "/synthetic", "branch": ""}')
        self.children.append(stage)
        return stage / "result"

    def combine(self):
        """Every merge must preserve its inputs and clean up its scratch files."""
        inputs = [self.original, *(c for c in self.children if c.exists())]
        before = [tree(p) for p in inputs]
        reports = a.combine(self.stage, self.children)
        self.assertEqual([tree(p) for p in inputs], before)
        self.assertEqual({p.name for p in self.stage.iterdir()}, {"original", "base"})
        self.assertEqual(len(reports), len(self.children))
        for report in reports:
            self.assertEqual(set(report), {"changed", "conflicts", "error"})
        return reports

    def ok(self, *changed):
        return {"changed": sorted(changed), "conflicts": [], "error": ""}

    def test_add_edit_delete_binary_mode_and_same_file(self):
        text = "".join(f"line {n}\n" for n in range(40))
        self.write("common", text)
        self.write("deleted")
        self.write("src/run")
        self.write("image", b"\x00old\xff")
        self.write("same")
        (self.original / "link").symlink_to("same")
        one, two = self.child(), self.child()
        self.write("common", text.replace("line 3\n", "first 3\n"), one)
        self.write("中文 目录/new [1]*.txt", "added\n", one)
        (one / "deleted").unlink()
        self.write("common", text.replace("line 33\n", "second 33\n"), two)
        self.write("image", b"\x00new\xfe\r\n", two)
        (two / "src/run").chmod(0o755)
        self.write("tool", b"#!/bin/sh\ntrue\n", two).chmod(0o755)

        self.assertEqual(
            self.combine(),
            [
                self.ok("common", "deleted", "中文 目录/new [1]*.txt"),
                self.ok("common", "image", "src/run", "tool"),
            ],
        )
        merged = text.replace("line 3\n", "first 3\n")
        merged = merged.replace("line 33\n", "second 33\n").encode()
        self.assertEqual(
            tree(self.base),
            {
                "common": (False, merged),
                "中文 目录": "dir",
                "中文 目录/new [1]*.txt": (False, b"added\n"),
                "image": (False, b"\x00new\xfe\r\n"),
                "src": "dir",
                "src/run": (True, b"original\n"),
                "tool": (True, b"#!/bin/sh\ntrue\n"),
                "same": (False, b"original\n"),
                "link": ("link", "same"),
            },
        )

    def test_conflicting_child_is_skipped_as_a_unit(self):
        for name in ("edited", "gone", "free"):
            self.write(name)
        self.write("binary", b"\x00old")
        one, two, three = self.child(), self.child(), self.child()
        self.write("edited", "one\n", one)
        self.write("binary", b"\x00one", one)
        self.write("created", "one\n", one)
        (one / "gone").unlink()
        for name in ("edited", "gone", "created"):
            self.write(name, "two\n", two)
        self.write("binary", b"\x00two", two)
        self.write("only-two", "two\n", two)
        self.write("free", "three\n", three)

        first, second, third = self.combine()
        self.assertEqual(first, self.ok("binary", "created", "edited", "gone"))
        self.assertEqual(second["changed"], [])
        self.assertEqual(second["conflicts"], ["binary", "created", "edited", "gone"])
        self.assertIn("edited", second["error"])
        self.assertEqual(third, self.ok("free"))
        self.assertEqual(
            tree(self.base),
            {
                "edited": (False, b"one\n"),
                "binary": (False, b"\x00one"),
                "created": (False, b"one\n"),
                "free": (False, b"three\n"),
            },
        )
        self.assertEqual((two / "only-two").read_text(), "two\n")

    def test_rebuild_ignores_previous_output_and_stale_scratch(self):
        self.write("file")
        self.write("file", "new\n", self.child())
        first = self.combine()
        expected = tree(self.base)
        self.write("file", "unfinished\n", self.base)
        self.write("junk", "junk\n", self.base)
        self.write(a._SCRATCH + "old/tree-0/file", "partial\n", self.stage)
        self.assertEqual(self.combine(), first)
        self.assertEqual(tree(self.base), expected)

    def test_interrupted_publish_can_be_retried(self):
        self.write("file")
        self.write("file", "new\n", self.child())
        self.combine()
        real = Path.rename

        def interrupted(path, target):
            if path.name == "ready":
                raise OSError("power loss")
            return real(path, target)

        with (
            patch.object(Path, "rename", interrupted),
            self.assertRaises(OSError),
        ):
            a.combine(self.stage, self.children)
        self.assertFalse(self.base.exists())
        self.assertEqual(self.combine(), [self.ok("file")])
        self.assertEqual((self.base / "file").read_text(), "new\n")

    def test_existing_output_link_is_not_followed(self):
        self.write("file")
        outside = self.home / "outside"
        self.write("keep", root=outside)
        self.base.symlink_to(outside)
        self.assertEqual(self.combine(), [])
        self.assertFalse(self.base.is_symlink())
        self.assertEqual(tree(self.base), tree(self.original))
        self.assertEqual(tree(outside), {"keep": (False, b"original\n")})

    def test_metadata_and_generated_files_are_excluded(self):
        self.write(".gitignore", "*.log\n")
        self.write("tracked.log")
        result = self.child()
        self.write("tracked.log", "edited\n", result)
        for name in (
            ".git/config",
            ".env",
            "node_modules/x.js",
            "__pycache__/x.pyc",
            ".DS_Store",
            "noise.log",
        ):
            self.write(name, "private\n", result)
        self.assertEqual(self.combine(), [self.ok("tracked.log")])
        self.assertEqual(
            tree(self.base),
            {
                ".gitignore": (False, b"*.log\n"),
                "tracked.log": (False, b"edited\n"),
            },
        )

    def test_unusable_children_do_not_block_others(self):
        self.write("file")
        self.child()
        shutil.rmtree(self.children[0] / "result")
        self.child()
        self.write("file", "different baseline\n", self.children[1] / "base")
        self.children.append(self.home / "missing")
        self.write("file", "new\n", self.child())
        self.child()
        *bad, good, unchanged = self.combine()
        self.assertEqual(len(bad), 3)
        for report, child in zip(bad, self.children, strict=False):
            self.assertEqual((report["changed"], report["conflicts"]), ([], []))
            self.assertIn(str(child), report["error"])
        self.assertIn("file", bad[1]["error"])
        self.assertEqual(good, self.ok("file"))
        self.assertEqual(unchanged, self.ok())
        self.assertEqual(tree(self.base), {"file": (False, b"new\n")})

    def test_partial_write_of_failed_child_is_discarded(self):
        self.write("file")
        self.write("file", "broken\n", self.child())
        self.write("other", "good\n", self.child())
        real = m.integrate

        def fail_first(root, base, result, store):
            if result.parent == self.children[0]:
                self.write("file", "partial\n", root)
                raise RuntimeError("synthetic failure")
            return real(root, base, result, store)

        with patch.object(m, "integrate", side_effect=fail_first):
            first, second = self.combine()
        self.assertIn("synthetic failure", first["error"])
        self.assertEqual(second, self.ok("other"))
        self.assertEqual(
            tree(self.base),
            {"file": (False, b"original\n"), "other": (False, b"good\n")},
        )

    def test_missing_original_keeps_existing_output(self):
        self.original.rmdir()
        self.write("file", root=self.base)
        with self.assertRaises(ValueError):
            a.combine(self.stage, [])
        self.assertTrue((self.base / "file").exists())


if __name__ == "__main__":
    unittest.main()
