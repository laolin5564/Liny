"""Check the regression runner itself without compiling apps or locking the desktop."""

import os
import plistlib
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(TemporaryDirectory()))
        self.stub("swiftc", """
while [ "$1" != -o ]; do shift; done
case "$2" in
  */QuickOpenTests) body='exit 17' ;;
  */QuickActionsTests) body='kill -KILL $$' ;;
  */ReviewNotesTests) body='exit 0' ;;
  *) body='echo tests passed' ;;
esac
printf '#!/bin/sh\\n%s\\n' "$body" > "$2"
chmod +x "$2"
""")
        self.stub("ioreg", """
cat "$TMPDIR/console"
if [ -f "$TMPDIR/next" ]; then mv "$TMPDIR/next" "$TMPDIR/console"; fi
""")

    def stub(self, name, body):
        file = self.tmp / name
        file.write_text("#!/bin/sh\nset -eu\n" + body)
        file.chmod(0o755)

    def check(self, *steps, **env):
        return subprocess.run(
            [str(ROOT / "tools/check.sh"), *steps], cwd=ROOT,
            env=dict(os.environ, TMPDIR=str(self.tmp), PATH=str(self.tmp) + ":" + os.environ["PATH"],
                     LINY_PYTHON=sys.executable, LINY_CHECK_JOBS="2") | env,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10,
        )

    def console(self, locked=False, name="console"):
        (self.tmp / name).write_bytes(plistlib.dumps({"IOConsoleUsers": [
            {"kCGSSessionOnConsoleKey": False, "CGSSessionScreenIsLocked": True},
            {"kCGSSessionOnConsoleKey": True, "kCGSSessionUserIDKey": os.getuid(),
             "CGSSessionScreenIsLocked": locked},
        ]}))

    def test_catalog_covers_each_offline_suite_once(self):
        result = self.check("--list")
        self.assertEqual(result.returncode, 0, result.stdout)
        names = result.stdout.splitlines()
        self.assertEqual(len(names), len(set(names)))
        tests = ROOT / "Tests"
        self.assertCountEqual([n for n in names if n.endswith("Tests")],
                              [p.stem for p in tests.rglob("*Tests.swift")])
        self.assertCountEqual([n for n in names if n.startswith("test_")],
                              [p.stem for p in tests.rglob("test*.py") if p.stem.isidentifier()])
        self.assertEqual("syntax-liny_wechat" in names, (ROOT / "Backend/remote/liny_wechat.py").is_file())
        self.assertEqual(self.check("unknown-filter").returncode, 2)

    def test_bad_parallelism_and_temp_directory_fail_promptly(self):
        for limit in ("0", "-1", "abc", "08", "9999999999999999999999"):
            with self.subTest(limit=limit):
                result = self.check("InboxTests", LINY_CHECK_JOBS=limit)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertIn("LINY_CHECK_JOBS", result.stdout)
        self.assertEqual(self.check("InboxTests", LINY_CHECK_JOBS="1").returncode, 0)
        self.assertEqual(self.check("InboxTests", TMPDIR=str(self.tmp / "missing")).returncode, 2)

    def test_checks_current_session_before_each_window_suite(self):
        self.console()
        self.console(True, "next")
        result = self.check("TranscriptTests", "SidebarTests")
        self.assertEqual(result.returncode, 3, result.stdout)
        self.assertIn("Swift 1 组", result.stdout)
        self.assertIn("tools/check.sh SidebarTests", result.stdout)
        self.assertNotIn("tools/check.sh TranscriptTests", result.stdout)
        self.assertFalse((self.tmp / "next").exists())

    def test_invalid_console_data_cannot_pass_as_unlocked(self):
        (self.tmp / "console").write_bytes(b"")
        result = self.check("SidebarTests")
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("无法确认", result.stdout)

    def test_crashes_missing_completion_and_locked_suites_are_reported_together(self):
        self.console(True)
        result = self.check("QuickOpenTests", "QuickActionsTests", "ReviewNotesTests", "SidebarTests")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("未通过 3 项", result.stdout)
        self.assertIn("没有完成标记", result.stdout)
        self.assertIn("没有运行", result.stdout)
        self.assertIn("tools/check.sh SidebarTests", result.stdout)

    def test_success_with_zero_python_tests_is_an_error(self):
        self.stub("empty-python", "echo 'Ran 0 tests in 0.0s'")
        result = self.check("test_team_proposal", LINY_PYTHON=str(self.tmp / "empty-python"))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("没有运行测试", result.stdout)
