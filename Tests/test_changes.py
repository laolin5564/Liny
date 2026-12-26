"""Exercise the app-facing file API only with temporary synthetic projects."""

import json
import os
import shutil
import subprocess
import sys
import unicodedata
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import changes as c
import mergekit as m

BACKEND = Path(__file__).resolve().parents[1] / "Backend"


class ChangesTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="MiniCode 项目 ' ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.root = self.home / "项目"
        self.root.mkdir()
        self.stage = self.home / "job"
        self.base = self.stage / "base"
        self.result = self.stage / "result"
        self.ref = ""

    def write(self, name, text="original\n"):
        path = self.root / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text(text)
        return path

    def git(self, *args):
        return m._git(self.root, *args).stdout.decode().strip()

    def dispatch(self):
        report = c.capture(self.root, self.base)
        self.ref = report["branch"]
        shutil.copytree(self.base, self.result, symlinks=True)
        return report

    def review(self):
        return c.summary(self.stage)

    def apply(self):
        return c.integrate(self.root, self.stage, self.ref)

    def undo(self):
        return c.undo(self.root, self.stage, self.ref)

    def batch(self, names, key="a1"):
        return c.integrate_subset(self.root, self.stage, self.ref, names, key)

    def revert(self, key="a1"):
        return c.undo_subset(self.root, self.stage, self.ref, key)

    def test_changed_file_review_binary_mode_and_literal_filenames(self):
        filename = "报告\t[1]* #.py"
        p = self.write(filename, "one\nold\n")
        self.write("-obsolete")
        self.write("launch")
        self.write("same")
        self.write(".env.production", "do not transport")
        info = self.dispatch()
        self.assertEqual(info["files"], 4)
        self.assertEqual(
            info["bytes"], sum(file.stat().st_size for file in self.base.iterdir())
        )
        self.assertFalse((self.base / ".env.production").exists())
        self.assertFalse(os.path.samefile(self.base / filename, p))
        (self.result / filename).write_text("one\nnew\nmore\n")
        (self.result / "launch").chmod(0o755)
        (self.result / "-obsolete").unlink()
        (self.result / "binary").write_bytes(b"header\x00\x01\xff")
        (self.result / "credentials.json").write_text("ignore")
        files = {item["path"]: item for item in self.review()}
        self.assertEqual(set(files), {filename, "-obsolete", "launch", "binary"})
        self.assertEqual(
            files[filename],
            {
                "path": filename,
                "kind": "modified",
                "plus": 2,
                "minus": 1,
                "binary": False,
            },
        )
        self.assertEqual(files["-obsolete"]["kind"], "deleted")
        self.assertTrue(files["binary"]["binary"])
        self.assertEqual(files["binary"]["kind"], "added")
        self.assertIn("二进制", c.diff(self.stage, "binary"))
        self.assertIn("-old\n+new\n+more\n", c.diff(self.stage, filename))
        self.assertIn("old mode 100644", c.diff(self.stage, "launch"))
        self.assertIn("deleted file mode", c.diff(self.stage, "-obsolete"))
        for bad in ["", "same", "*.py", "../turn.json", "/tmp", ".env", None, "a\0"]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                c.diff(self.stage, bad)
        self.assertEqual(self.apply()["status"], "applied")
        self.assertFalse((self.root / "credentials.json").exists())
        self.assertEqual((self.root / "binary").read_bytes(), b"header\x00\x01\xff")
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(p.read_text(), "one\nold\n")

    def test_snapshot_is_isolated_and_review_does_not_change_after_edit(self):
        f = self.write("file")
        self.dispatch()
        (self.result / "file").write_text("reviewed\n")
        self.review()
        (self.result / "file").write_text("different\n")
        self.assertIn("+reviewed", c.diff(self.stage, "file"))
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.read_text(), "reviewed\n")

    def test_partial_conflict_retry_and_independent_undo(self):
        a = self.write("冲突")
        b = self.write("独立")
        self.dispatch()
        for path in (a, b):
            (self.result / path.name).write_text("remote\n")
        a.write_text("on MacBook\n")
        files = self.review()
        c.compact(self.stage)
        all_changes = self.batch([p["path"] for p in files], "fab")
        self.assertEqual(all_changes["conflicts"], [a.name])
        self.assertEqual(b.read_text(), "original\n")
        applied = self.batch([b.name])
        self.assertEqual(
            applied,
            {"status": "applied", "changed": [b.name], "conflicts": [], "reason": ""},
        )
        self.assertEqual(self.batch([b.name]), applied)
        self.assertEqual(a.read_text(), "on MacBook\n")
        self.assertEqual(b.read_text(), "remote\n")
        self.assertEqual(self.batch([a.name], "a2")["status"], "conflict")
        a.write_text("original\n")
        self.assertEqual(self.batch([a.name], "a2")["status"], "applied")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(a.read_text(), "remote\n")
        self.assertEqual(b.read_text(), "original\n")
        self.assertEqual(self.batch([b.name]), applied)
        self.assertEqual(b.read_text(), "remote\n")
        self.assertEqual(self.revert("a2")["status"], "reverted")
        self.assertEqual(a.read_text(), "original\n")
        self.assertEqual(b.read_text(), "remote\n")
        with self.assertRaises(ValueError):
            self.batch([a.name])
        for bad in ["", "1/../", "uppercase", ".", None]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.batch([b.name], bad)
        for names in [[], ["../file"], ["unrelated"], [None], None]:
            with self.subTest(names=names), self.assertRaises(ValueError):
                self.batch(names, "abba")

    def test_compaction_restart_and_private_git_history(self):
        f = self.write("text", "".join(f"{i}\n" for i in range(50)))
        noise = self.root / "irrelevant.bin"
        noise.write_bytes(os.urandom(1024 * 1024))
        self.dispatch()
        (self.result / "text").write_text(
            f.read_text().replace("9\n10\n", "nine\n10\n")
        )
        f.write_text(f.read_text().replace("42\n", "local\n"))
        review = self.review()
        self.assertEqual(self.apply()["status"], "applied")
        for _ in range(2):
            self.assertEqual(c.compact(self.stage), {"compacted": True, "files": 1})
        self.assertFalse(self.base.exists())
        self.assertFalse(self.result.exists())
        size = sum(p.stat().st_size for p in self.stage.rglob("*") if p.is_file())
        self.assertLess(size, noise.stat().st_size // 2)
        repo = self.stage / "integration/isolated.git"
        m._git(self.stage, "gc", "--prune=now", repo=repo)
        self.assertEqual(review, self.review())
        self.assertIn("+nine", c.diff(self.stage, "text"))
        # A freshly launched helper can undo after all full snapshots are gone.
        body = (
            "import sys, json; from pathlib import Path; sys.path.insert(0, sys.argv[1]); "
            "import changes; print(json.dumps(changes.undo(Path(sys.argv[2]), Path(sys.argv[3]), '')))"
        )
        out = subprocess.check_output(
            [sys.executable, "-c", body, BACKEND, self.root, self.stage]
        )
        self.assertEqual(json.loads(out)["status"], "reverted")
        self.assertIn("local\n", f.read_text())
        self.assertNotIn("nine\n", f.read_text())
        self.assertEqual(self.apply()["status"], "applied")
        self.assertIn("nine\n", f.read_text())

    def test_compaction_requires_complete_preview_and_valid_git_objects(self):
        self.write("file")
        self.dispatch()
        (self.result / "file").write_text("edit\n")
        with self.assertRaises(ValueError):
            c.compact(self.stage)
        self.review()
        repo = self.stage / "integration/isolated.git"
        oid = (
            m._git(self.stage, "rev-parse", "refs/minicode/result:file", repo=repo)
            .stdout.decode()
            .strip()
        )
        (repo / "objects" / oid[:2] / oid[2:]).unlink()
        with self.assertRaises(RuntimeError):
            c.compact(self.stage)
        self.assertTrue(self.base.exists())
        self.assertEqual((self.result / "file").read_text(), "edit\n")

    def test_empty_project_compaction_and_first_created_file(self):
        self.dispatch()
        (self.result / "new").write_text("first\n")
        self.assertEqual(self.review()[0]["kind"], "added")
        c.compact(self.stage)
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(list(self.root.iterdir()), [])

    def test_empty_or_unchanged_does_not_capture_future_local_work(self):
        self.dispatch()
        self.assertEqual(self.review(), [])
        c.compact(self.stage)
        p = self.write("later")
        self.assertEqual(self.apply()["status"], "unchanged")
        self.assertEqual(self.undo()["status"], "unchanged")
        self.assertEqual(p.read_text(), "original\n")

    def test_subfolder_untracked_newlines_and_normalized_unicode(self):
        self.git("init", "-q", "-b", "main")
        self.write(".gitignore", "src/bulk/\n")
        self.write("outside.md")
        self.write("src/bulk/skip.py")
        self.root /= "src"
        f = self.write("cafe\u0301\n.txt")
        self.git("add", ".")
        index = self.root.parent / ".git/index"
        before = index.read_bytes()
        self.write("note.txt")
        report = self.dispatch()
        self.assertEqual(report["branch"], "main")
        self.assertEqual(report["files"], 2)
        self.assertFalse((self.base / "outside.md").exists())
        self.assertFalse((self.base / "bulk").exists())
        (self.result / f.name).write_text("new\n")
        review = self.review()
        self.assertEqual(len(review), 1)
        self.assertEqual(unicodedata.normalize("NFC", review[0]["path"]), "café\n.txt")
        self.assertIn("+new", c.diff(self.stage, review[0]["path"]))
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.read_text(), "new\n")
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(index.read_bytes(), before)

    def test_branch_protection_before_apply_and_undo(self):
        self.git("init", "-q", "-b", "main")
        f = self.write("file")
        self.git("add", ".")
        self.git("commit", "-qm", "seed")
        self.dispatch()
        (self.result / "file").write_text("edited\n")
        self.review()
        self.git("checkout", "-qb", "separate")
        self.assertEqual(self.apply()["reason"], "branch_changed")
        self.assertEqual(f.read_text(), "original\n")
        self.git("checkout", "-q", "main")
        self.assertEqual(self.apply()["status"], "applied")
        self.git("checkout", "-q", "separate")
        self.assertEqual(self.undo()["reason"], "branch_changed")
        self.assertEqual(f.read_text(), "edited\n")
        self.git("checkout", "-q", "main")
        self.assertEqual(self.undo()["status"], "reverted")
        self.git("checkout", "-q", "--detach")
        self.assertEqual(m.branch(self.root), self.git("rev-parse", "HEAD"))
        self.assertEqual(self.apply()["reason"], "branch_changed")
        with self.assertRaises(ValueError):
            c.integrate(self.home, self.stage, "main")
        with self.assertRaises(ValueError):
            c.integrate(self.root, self.stage, "separate")

    def test_change_of_branch_after_check_preserves_project(self):
        self.git("init", "-q", "-b", "main")
        f = self.write("file")
        self.dispatch()
        (self.result / "file").write_text("remote\n")
        real = m._make_patch

        def drift(*args):
            status = real(*args)
            self.git("symbolic-ref", "HEAD", "refs/heads/moved")
            return status

        with patch.object(m, "_make_patch", side_effect=drift):
            self.assertEqual(self.apply()["reason"], "branch_changed")
        self.assertEqual(f.read_text(), "original\n")

    def test_file_directory_conversion_conflict_and_cleanup(self):
        f = self.write("folder/item")
        self.dispatch()
        shutil.rmtree(self.result / "folder")
        (self.result / "folder").write_text("plain\n")
        self.review()
        self.assertEqual(c.diff(self.stage, "folder").count("diff --git"), 1)
        extra = self.write("folder/new-local")
        self.assertEqual(set(self.apply()["conflicts"]), {"folder", "folder/item"})
        self.assertTrue(f.exists())
        self.assertTrue(extra.exists())
        extra.unlink()
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual((self.root / "folder").read_text(), "plain\n")
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(f.read_text(), "original\n")

    def test_rename_is_one_conflict_group_and_preserves_modes(self):
        f = self.write("old")
        f.chmod(0o710)
        self.dispatch()
        (self.result / "old").rename(self.result / "new")
        self.review()
        c.compact(self.stage)
        target = self.write("new", "new on MacBook\n")
        self.assertEqual(set(self.apply()["conflicts"]), {"old", "new"})
        self.assertTrue(f.exists())
        target.unlink()
        f.write_text("local\n")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(target.read_text(), "local\n")
        self.assertEqual(target.stat().st_mode & 0o777, 0o710)
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(f.read_text(), "local\n")
        self.assertEqual(f.stat().st_mode & 0o777, 0o710)

    def test_executable_mode_survives_undo(self):
        f = self.write("odd")
        f.chmod(0o710)
        self.dispatch()
        (self.result / "odd").chmod(0o644)
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(f.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(f.stat().st_mode & 0o777, 0o710)

    def test_case_only_rename_and_undo_keep_local_edits(self):
        f = self.write("Case")
        self.dispatch()
        (self.result / "Case").rename(self.result / "case")
        self.assertEqual({item["path"] for item in self.review()}, {"Case", "case"})
        f.write_text("local\n")
        c.compact(self.stage)
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(os.listdir(self.root), ["case"])
        self.assertEqual((self.root / "case").read_text(), "local\n")
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(os.listdir(self.root), ["Case"])
        self.assertEqual(f.read_text(), "local\n")

    def test_case_only_rename_conflict_does_not_delete_source(self):
        f = self.write("Case")
        self.dispatch()
        (self.result / "Case").rename(self.result / "case")
        (self.result / "case").write_text("new\n")
        f.write_text("local\n")
        report = self.apply()
        self.assertEqual(report["status"], "conflict")
        self.assertEqual(set(report["conflicts"]), {"Case", "case"})
        self.assertEqual(f.read_text(), "local\n")

    def test_case_only_rename_recovery_between_edit_and_rename(self):
        f = self.write("Case")
        if not (self.root / "case").exists():
            self.skipTest("case-sensitive test volume")
        f.chmod(0o600)
        self.dispatch()
        (self.result / "Case").rename(self.result / "case")
        (self.result / "case").write_text("new\n")
        self.review()
        with (
            patch.object(Path, "rename", side_effect=OSError("power loss")),
            self.assertRaises(OSError),
        ):
            self.apply()
        self.assertEqual(os.listdir(self.root), ["Case"])
        self.assertEqual(f.read_text(), "new\n")
        self.assertEqual(self.apply()["status"], "applied")
        self.assertEqual(os.listdir(self.root), ["case"])
        self.assertEqual((self.root / "case").stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertEqual(os.listdir(self.root), ["Case"])
        self.assertEqual(f.read_text(), "original\n")

    def test_external_local_symlink_cannot_redirect_new_link_or_nested_file(self):
        outside = self.home / "external"
        outside.mkdir()
        self.write("safe")
        (self.root / "escape").symlink_to(outside)
        (self.root / "internal").symlink_to("safe")
        self.dispatch()
        self.assertFalse((self.base / "escape").exists())
        self.assertTrue((self.base / "internal").is_symlink())
        (self.result / "escape").mkdir()
        (self.result / "escape" / "oops").write_text("outside attempt")
        (self.result / "link").symlink_to("escape/private")
        (self.result / "internal").unlink()
        (self.result / "internal").symlink_to("safe2")
        self.review()
        self.assertEqual(self.batch(["escape/oops"], "ab")["reason"], "path")
        self.assertEqual(self.batch(["link"], "ac")["reason"], "path")
        self.assertEqual(list(outside.iterdir()), [])
        self.assertFalse((self.root / "link").is_symlink())
        self.assertEqual(self.batch(["internal"])["status"], "applied")
        self.assertEqual(os.readlink(self.root / "internal"), "safe2")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(os.readlink(self.root / "internal"), "safe")

    def test_recover_interrupted_subset_write(self):
        for name in ["a", "b"]:
            self.write(name)
        self.dispatch()
        for name in ["a", "b"]:
            (self.result / name).write_text("new\n")
        self.review()
        c.compact(self.stage)
        real = m._git

        def interrupted(root, *args, **kw):
            if args[:2] == ("apply", "--whitespace=nowarn"):
                (self.root / "a").write_text("new\n")
                raise OSError("power loss")
            return real(root, *args, **kw)

        with (
            patch.object(m, "_git", side_effect=interrupted),
            self.assertRaises(OSError),
        ):
            self.batch(["a", "b"])
        self.assertEqual((self.root / "b").read_text(), "original\n")
        self.assertEqual(self.batch(["a", "b"])["status"], "applied")
        self.assertEqual((self.root / "a").read_text(), "new\n")
        self.assertEqual((self.root / "b").read_text(), "new\n")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual((self.root / "a").read_text(), "original\n")
        self.assertEqual((self.root / "b").read_text(), "original\n")

    def test_interrupted_write_does_not_overwrite_subsequent_user_edit(self):
        f = self.write("target.txt")
        self.dispatch()
        (self.result / f.name).write_text("new\n")
        real = m._save

        def interrupted(store, name, obj):
            real(store, name, obj)
            if name == "pending.json":
                raise OSError("power loss")

        with (
            patch.object(m, "_save", side_effect=interrupted),
            self.assertRaises(OSError),
        ):
            self.apply()
        f.write_text("independent user change\n")
        with self.assertRaises(RuntimeError):
            self.apply()
        self.assertEqual(f.read_text(), "independent user change\n")

    def test_concurrent_parent_and_subproject_writes(self):
        p = self.write("sub/common", "".join(f"line {n}\n" for n in range(50)))
        self.dispatch()
        secondary = self.home / "second"
        sub = self.root / "sub"
        c.capture(sub, secondary / "base")
        shutil.copytree(secondary / "base", secondary / "result")
        targets = [(self.result / "sub/common", 6), (secondary / "result/common", 25)]
        for target, index in targets:
            target.write_text(
                target.read_text().replace(f"line {index}\n", f"edit {index}\n")
            )
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [
                pool.submit(self.apply),
                pool.submit(c.integrate, sub, secondary, ""),
            ]
            for item in futures:
                self.assertEqual(item.result()["status"], "applied")
        self.assertIn("edit 6\n", p.read_text())
        self.assertIn("edit 25\n", p.read_text())
        self.assertEqual(self.undo()["status"], "reverted")
        self.assertIn("line 6\n", p.read_text())
        self.assertIn("edit 25\n", p.read_text())

    def test_concurrent_replay_and_archive(self):
        self.write("a")
        self.dispatch()
        (self.result / "a").write_text("new\n")
        self.review()
        with ThreadPoolExecutor(max_workers=5) as pool:
            jobs = [pool.submit(self.batch, ["a"]) for _ in range(3)]
            digest = pool.submit(c.compact, self.stage)
            patch_text = pool.submit(c.diff, self.stage, "a")
            self.assertTrue(digest.result()["compacted"])
            self.assertIn("+new", patch_text.result())
            self.assertEqual([i.result()["status"] for i in jobs], ["applied"] * 3)
        self.assertEqual(self.revert()["status"], "reverted")

    def test_undo_only_uses_paths_that_were_actually_written(self):
        a, b = self.write("a"), self.write("b")
        self.dispatch()
        for name in ["a", "b"]:
            (self.result / name).write_text("new\n")
        a.write_text("new\n")
        self.assertEqual(self.batch(["a", "b"])["changed"], ["b"])
        a.unlink()
        a.mkdir()
        self.write("a/local", "local\n")
        self.assertEqual(self.revert()["status"], "reverted")
        self.assertEqual(b.read_text(), "original\n")
        self.assertEqual((a / "local").read_text(), "local\n")
        self.assertEqual(self.batch(["a", "b"])["conflicts"], ["a"])

    def test_editor_save_after_journal_keeps_unrelated_subset_available(self):
        a, b = self.write("a"), self.write("b")
        self.dispatch()
        for name in ["a", "b"]:
            (self.result / name).write_text("new\n")
        real = m._save

        def late_save(store, name, obj):
            real(store, name, obj)
            if name == "pending.json":
                a.write_text("editor\n")

        with patch.object(m, "_save", side_effect=late_save):
            report = self.apply()
        self.assertEqual(report["reason"], "local_changes")
        self.assertEqual(report["conflicts"], ["a"])
        self.assertEqual(a.read_text(), "editor\n")
        self.assertEqual(b.read_text(), "original\n")
        self.assertEqual(self.batch(["b"])["status"], "applied")
        self.assertEqual(self.apply()["status"], "conflict")
        self.assertEqual(a.read_text(), "editor\n")

    def test_new_file_avoids_existing_directory_alias(self):
        self.dispatch()
        (self.result / "docs").mkdir()
        (self.result / "docs/note").write_text("new\n")
        (self.root / "Docs").mkdir()
        if not (self.root / "docs").exists():
            self.skipTest("case-sensitive test volume")
        self.assertEqual(self.apply()["conflicts"], ["docs/note"])
        self.assertFalse((self.root / "Docs/note").exists())


if __name__ == "__main__":
    unittest.main()
