"""Offline macbook_exec tests using synthetic directories and a fake transport."""

import hashlib
import shutil
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import macbook_exec

JID, SID = "a" * 32, "b" * 32
SUBDIR = "中文 目录"


def tree(root):
    return {
        str(p.relative_to(root)): p.read_bytes() if p.is_file() else None
        for p in root.rglob("*")
    }


class FakeTransport:
    """Copies the synthetic remote directory; never touches SSH."""

    def __init__(self, remote):
        self.remote = remote
        self.calls = []
        self.error = None

    def live_snapshot(self, jid, sid, base, dest):
        self.calls.append((jid, sid, Path(base), Path(dest)))
        if self.error:
            raise self.error
        assert not Path(dest).exists()
        shutil.copytree(self.remote, dest)
        return hashlib.sha256(
            repr(sorted(tree(self.remote).items())).encode()
        ).hexdigest()


class MacbookExecTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.project, self.remote = root / "project", root / "remote"
        self.stage = root / "stage"
        self.base = self.stage / "base"
        for folder, text in (
            (self.project, "project-version"),
            (self.base, "base-version"),
            (self.remote, "remote-one"),
        ):
            (folder / SUBDIR).mkdir(parents=True)
            (folder / "source.txt").write_text(text, encoding="utf-8")
            (folder / SUBDIR / "nested.txt").write_text(
                "nested-" + text, encoding="utf-8"
            )
        self.transport = FakeTransport(self.remote)
        turn = dict(jid=JID, sid=SID, project=str(self.project), mode="agent")
        self.runner = macbook_exec.Executor(self.transport, turn, self.stage)
        self.addCleanup(self.runner.close)

    def run_command(self, command, **options):
        result = self.runner.call("macbook_exec", {"command": command, **options})
        self.assertIsInstance(result["isError"], bool)
        return result, result["content"][0]["text"]

    def assert_ok(self, command, **options):
        result, text = self.run_command(command, **options)
        self.assertFalse(result["isError"], text)
        return text

    def test_default_runs_current_remote_version(self):
        text = self.assert_ok("cat source.txt")
        self.assertIn("remote-one", text)
        self.assertNotIn("base-version", text)
        self.assertNotIn("project-version", text)
        self.assertEqual(len(self.transport.calls), 1)
        self.assertEqual(self.transport.calls[0][:3], (JID, SID, self.base))

    def test_each_call_fetches_a_fresh_version(self):
        self.assertIn("remote-one", self.assert_ok("cat source.txt", target="snapshot"))
        (self.remote / "source.txt").write_text("remote-two", encoding="utf-8")
        text = self.assert_ok("cat source.txt", target="snapshot")
        self.assertIn("remote-two", text)
        self.assertNotIn("remote-one", text)
        self.assertEqual(len(self.transport.calls), 2)

    def test_snapshot_writes_do_not_leak(self):
        folders = (self.project, self.base, self.remote)
        before = [tree(folder) for folder in folders]
        text = self.assert_ok(
            "printf polluted > source.txt; printf new > extra.txt; "
            "cat source.txt extra.txt"
        )
        self.assertIn("pollutednew", text)
        self.assertEqual([tree(folder) for folder in folders], before)
        # The next call must not see files left behind by the previous one.
        text = self.assert_ok("test ! -e extra.txt && cat source.txt")
        self.assertIn("remote-one", text)

    def test_parallel_member_uses_its_snapshot_for_project_commands(self):
        self.runner.child = True
        text = self.assert_ok("cat source.txt; printf done > marker.txt", target="project")
        self.assertIn("remote-one", text)
        self.assertFalse((self.project / "marker.txt").exists())

    def test_project_target_runs_in_original_without_snapshot(self):
        base, remote = tree(self.base), tree(self.remote)
        text = self.assert_ok(
            "cat source.txt; printf done > marker.txt", target="project"
        )
        self.assertIn("project-version", text)
        self.assertEqual(
            (self.project / "marker.txt").read_text(encoding="utf-8"), "done"
        )
        self.assertEqual(self.transport.calls, [])
        self.assertEqual((tree(self.base), tree(self.remote)), (base, remote))

    def test_cwd_accepts_chinese_and_spaces(self):
        for target, expected in (
            ("snapshot", "nested-remote-one"),
            ("project", "nested-project-version"),
        ):
            with self.subTest(target=target):
                self.assertIn(
                    expected,
                    self.assert_ok("cat nested.txt", cwd=SUBDIR, target=target),
                )

    def test_failure_reports_both_streams_and_exit_code(self):
        res, text = self.run_command(
            "printf 'visible-out\\n'; printf '错误-err\\n' >&2; exit 37"
        )
        self.assertTrue(res["isError"])
        self.assertIn("visible-out", text)
        self.assertIn("错误-err", text)
        self.assertRegex(text, r"(?<!\d)37(?!\d)")

    def test_transport_failure_never_falls_back(self):
        self.transport.error = RuntimeError("synthetic transport failure")
        folders = (self.project, self.base, self.remote)
        before = [tree(folder) for folder in folders]
        # An absolute marker reveals execution in any directory, not just the project.
        marker = self.stage.parent / "executed.txt"
        result, _ = self.run_command(f"printf bad > local.txt; printf bad > '{marker}'")
        self.assertTrue(result["isError"])
        self.assertEqual(len(self.transport.calls), 1)
        self.assertFalse(marker.exists())
        self.assertEqual([tree(folder) for folder in folders], before)


if __name__ == "__main__":
    unittest.main()
