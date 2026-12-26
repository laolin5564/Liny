"""Offline acceptance runner tests using synthetic directories and tiny commands."""

import os
import shlex
import signal
import subprocess
import sys
import time
import tracemalloc
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1] / "Backend"
sys.path.insert(0, str(BACKEND))
import acceptance  # noqa: E402

PYTHON = shlex.quote(sys.executable)


class AcceptanceTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.work = self.root / "候选 副本"
        self.work.mkdir()
        self.log = self.root / "logs" / "nested" / "run.log"
        # Keep the tester's own login profile out of these results.
        home = self.root / "home"
        home.mkdir()
        env = patch.dict(os.environ, HOME=str(home), ZDOTDIR=str(home))
        env.start()
        self.addCleanup(env.stop)

    def run_command(self, command, cancelled=lambda: False, progress=None, **paths):
        result = acceptance.run(
            paths.get("work", self.work),
            command,
            paths.get("log", self.log),
            cancelled,
            progress,
        )
        self.assertEqual(set(result), {"state", "exitCode", "output"})
        self.assertIsInstance(result["output"], str)
        self.assertFalse(acceptance._active)
        return result

    def python(self, source):
        script = self.root / "script.py"
        script.write_text(source, encoding="utf-8")
        return f"{PYTHON} -B {shlex.quote(str(script))}"

    def assert_gone(self, *files):
        for file in files:
            pid = int(file.read_text())
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.02)
            else:
                os.kill(pid, signal.SIGKILL)
                self.fail(f"{file.name}: process {pid} survived")

    def test_profile_cannot_move_a_check_out_of_its_copy(self):
        directory = self.work / "第二份 ' $candidate"
        directory.mkdir()
        (self.root / "home" / ".zprofile").write_text('cd "$HOME"\n')
        (self.root / "home" / "check").write_text("exit 0\n")
        (directory / "check").write_text("exit 13\n")
        result = self.run_command("pwd; /bin/sh check", work=directory)
        self.assertEqual(result["exitCode"], 13)
        self.assertIn(str(directory), result["output"])

    def test_cancellation_during_short_process_wait(self):
        flag = self.work / "stop"
        result = self.run_command("touch stop; sleep 0.02; echo done", flag.exists)
        self.assertEqual(result["state"], "cancelled")
        self.assertIsNone(result["exitCode"])

    def test_success_merges_streams_in_work_directory(self):
        result = self.run_command(
            'print -r -- 输出; print -r -- 错误 >&2; print -r -- "$PWD"; /bin/pwd -P'
        )
        self.assertEqual(
            result,
            {
                "state": "passed",
                "exitCode": 0,
                "output": f"输出\n错误\n{self.work}\n{self.work}\n",
            },
        )
        self.assertEqual(self.log.read_text(encoding="utf-8"), result["output"])

    def test_nonzero_exit_and_signal(self):
        result = self.run_command("print 失败原因; exit 37")
        self.assertEqual((result["state"], result["exitCode"]), ("failed", 37))
        self.assertIn("失败原因", result["output"])
        result = self.run_command("exit 5")
        self.assertIn("5", result["output"])
        result = self.run_command("kill -KILL $$")
        self.assertEqual((result["state"], result["exitCode"]), ("failed", 137))

    def test_external_git_context_is_removed(self):
        with patch.dict(
            os.environ,
            GIT_DIR="/other/.git",
            GIT_WORK_TREE="/other",
            GIT_INDEX_FILE="/i",
        ):
            result = self.run_command(
                'print -r -- "${GIT_DIR-无}${GIT_WORK_TREE-无}${GIT_INDEX_FILE-无}"; '
                'print -r -- "$GIT_CEILING_DIRECTORIES"'
            )
        self.assertEqual(result["output"], f"无无无\n{self.root}\n")

    def test_errors_are_reported(self):
        for command, paths in (
            ("true", {"work": self.root / "missing"}),
            ("true", {"log": self.root}),
            ("  ", {}),
            ("true\0", {}),
        ):
            with self.subTest(command=command, paths=paths):
                result = self.run_command(command, **paths)
                self.assertEqual((result["state"], result["exitCode"]), ("error", None))
                self.assertTrue(result["output"])

    def test_callback_failures(self):
        def broken(*_):
            raise RuntimeError("合成异常")

        result = self.run_command("print 开始; sleep 0.8; print 结束", progress=broken)
        self.assertEqual(result["state"], "passed")
        self.assertIn("结束", result["output"])

        pid = self.work / "pid"

        def broken_cancel():
            if pid.exists() and pid.read_text().strip():
                raise RuntimeError("合成异常")
            return False

        result = self.run_command("print $$ > pid; sleep 60; true", broken_cancel)
        self.assertEqual((result["state"], result["exitCode"]), ("error", None))
        self.assertIn("合成异常", result["output"])
        self.assert_gone(pid)

    def test_cancelled_before_start_never_runs(self):
        result = self.run_command("touch ran", lambda: True)
        self.assertEqual((result["state"], result["exitCode"]), ("cancelled", None))
        self.assertFalse((self.work / "ran").exists())

    def test_cancel_kills_stubborn_and_detached_descendants(self):
        detach = self.python(
            "import subprocess, time\n"
            "p = subprocess.Popen(['/bin/sleep', '60'], start_new_session=True)\n"
            "open('detached', 'w').write(str(p.pid))\n"
            "open('ready', 'w').close()\n"
            "time.sleep(60)\n"
        )
        started = time.monotonic()
        result = self.run_command(
            "print 已开始; print $$ > shell; (trap '' TERM; exec sleep 60) & "
            f"print $! > stubborn; {detach}; true",
            (self.work / "ready").exists,
        )
        self.assertLess(time.monotonic() - started, 20)
        self.assertEqual((result["state"], result["exitCode"]), ("cancelled", None))
        self.assertIn("已开始", result["output"])
        self.assertIn("取消", result["output"])
        self.assert_gone(*(self.work / n for n in ("shell", "stubborn", "detached")))

    def test_background_child_neither_blocks_nor_survives(self):
        started = time.monotonic()
        result = self.run_command("sleep 60 & print $! > pid; print 完成")
        self.assertLess(time.monotonic() - started, 20)
        self.assertEqual((result["state"], result["output"]), ("passed", "完成\n"))
        self.assert_gone(self.work / "pid")

    def test_parallel_runs_overlap_and_stay_separate(self):
        def launch(number):
            work = self.root / f"work-{number}"
            work.mkdir()
            # Succeeds only when all three commands are alive at the same time.
            return acceptance.run(
                work,
                f"touch ../ready-{number}; for n in {{1..200}}; do "
                "files=(../ready-*(N)); (( $#files == 3 )) && "
                f"{{ print 任务{number}; exit {number}; }}; sleep 0.05; done; exit 99",
                self.root / f"{number}.log",
                lambda: False,
            )

        with ThreadPoolExecutor(3) as pool:
            results = list(pool.map(launch, range(3)))
        for number, result in enumerate(results):
            self.assertEqual(result["exitCode"], number)
            self.assertEqual(result["output"], f"任务{number}\n")

    def test_huge_output_without_newline_uses_bounded_memory(self):
        command = self.python(
            "import sys\n"
            "for _ in range(128):\n"
            "    sys.stdout.buffer.write('界'.encode() * 21845)\n"
            "sys.stdout.buffer.write(b'\\xff' + '结尾'.encode())\n"
        )
        tracemalloc.start()
        try:
            result = self.run_command(command, progress=lambda text: None)
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        self.assertEqual(result["state"], "passed")
        self.assertEqual(self.log.stat().st_size, 128 * 21845 * 3 + 7)
        self.assertLess(peak, 4 * 1024 * 1024)
        self.assertLessEqual(
            len(result["output"]), acceptance.OUTPUT_CHARS + len(acceptance.OMITTED)
        )
        self.assertTrue(result["output"].startswith(acceptance.OMITTED + "界"))
        self.assertTrue(result["output"].endswith("界\ufffd结尾"))

    def test_terminal_sequences_become_readable(self):
        result = self.run_command(
            r"printf '\033[1;31m红\033[0m\r进度 1\r进度 2\r\n\033]0;title\007完\tok\000\n'"
        )
        self.assertEqual(result["output"], "进度 2\n完\tok\n")
        self.assertIn(b"\x1b[1;31m", self.log.read_bytes())

    def test_progress_reports_whole_characters_while_running(self):
        seen = []
        # The first two bytes of 界 arrive well before the third.
        result = self.run_command(
            r"printf '第一\n\347\225'; sleep 1.5; printf '\214\n'", progress=seen.append
        )
        self.assertEqual(result["output"], "第一\n界\n")
        self.assertEqual(seen[0], "第一\n")
        self.assertLessEqual(len(seen), 5)

    def test_interpreter_exit_stops_commands_and_keeps_stdout_clean(self):
        pid = self.work / "pid"
        source = (
            "import sys, threading, time\n"
            "from pathlib import Path\n"
            "sys.path.insert(0, sys.argv[1])\n"
            "import acceptance\n"
            "work, log = map(Path, sys.argv[2:])\n"
            "command = 'print 输出; sleep 60 & print $! > pid; wait'\n"
            "threading.Thread(target=acceptance.run, daemon=True,\n"
            "    args=(work, command, log, lambda: False)).start()\n"
            "pid = work / 'pid'\n"
            "deadline = time.monotonic() + 15\n"
            "while time.monotonic() < deadline:\n"
            "    if pid.exists() and pid.read_text().strip(): break\n"
            "    time.sleep(0.02)\n"
        )
        done = subprocess.run(
            [
                sys.executable,
                "-B",
                "-c",
                source,
                str(BACKEND),
                str(self.work),
                str(self.log),
            ],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=40,
        )
        self.assertEqual((done.returncode, done.stdout), (0, b""), done.stderr)
        self.assertIn("输出", self.log.read_text(encoding="utf-8"))
        self.assert_gone(pid)


if __name__ == "__main__":
    unittest.main()
