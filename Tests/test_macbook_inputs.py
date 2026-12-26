"""Exercise local command inputs using disposable, synthetic projects."""

import errno
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import macbook_inputs as inputs


class MacBookInputsTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory(prefix="本机依赖 ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.project, self.base, self.work = (
            self.home / name for name in ("项目", "base", "workspace")
        )
        for path in (self.project, self.base, self.work):
            path.mkdir()

    def put(self, name, root=None, text="local"):
        path = (root or self.project) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def hydrate(self):
        inputs.hydrate(self.project, self.base, self.work)

    def test_uses_only_development_inputs_and_keeps_originals_private(self):
        wanted = (
            ".env",
            "work/dev.env",
            "apps/前 端/.env.test.local",
            "node_modules/lib/index.js",
            "apps/前 端/node_modules/tool/bin",
            ".venv/lib/example.py",
            "services/api/venv/pyvenv.cfg",
        )
        for name in wanted:
            self.put(name)
        for name in (
            "work/data.dump",
            "work/check.sh",
            "apps/前 端/src/app.js",
            ".git/.env",
            "nested/.git/HEAD",
            "nested/work/dev.env",
            "node_modules/lib/.git/logs/HEAD",
            "dist/.env",
            ".cache/node_modules/lib/a",
            "tmp/work/dev.env",
            "credentials.json",
        ):
            self.put(name)
        self.hydrate()
        self.assertEqual(
            {
                str(p.relative_to(self.work))
                for p in self.work.rglob("*")
                if p.is_file()
            },
            set(wanted),
        )
        for name in wanted:
            out = self.work / name
            self.assertFalse(out.samefile(self.project / name))
            out.write_text("updated")
            self.assertEqual((self.project / name).read_text(), "local")
        self.assertFalse(any(self.base.iterdir()))

    def test_existing_and_deleted_paths_take_precedence(self):
        for name in (
            "work/dev.env",
            "removed/.env",
            "removed/node_modules/tool/bin",
            "new/.env.test",
            "node_modules/lib/index.js",
            "changed/work/dev.env",
        ):
            self.put(name)
        self.put("work/dev.env", self.base)
        self.put("removed/package.json", self.base)
        self.put("new/.env.test", self.work, "mini")
        self.put("node_modules/lib/index.js", self.work, "mini")
        self.put("changed", self.work, "mini")
        self.hydrate()
        self.assertFalse((self.work / "work").exists())
        self.assertFalse((self.work / "removed").exists())
        for name in ("new/.env.test", "node_modules/lib/index.js", "changed"):
            self.assertEqual((self.work / name).read_text(), "mini")

    def test_links_do_not_redirect_copies_or_link_back_to_the_project(self):
        outside = self.home / "outside"
        outside.mkdir()
        self.put("work/dev.env")
        (self.work / "work").symlink_to(outside)
        self.put("client/node_modules/tool/bin")
        (self.work / "client").symlink_to(self.project / "client")
        (self.project / ".env").symlink_to(self.put("outside/value", self.home))
        (self.project / "alias").symlink_to(outside)
        (self.project / ".venv").symlink_to(outside)
        self.put("outside/dev.env", self.home, "untouched")
        self.put("node_modules/mod/run.js")
        self.put("packages/app/main.js")
        self.put("packages/app/main.js", self.work, "mini")
        libs = self.project / "node_modules"
        (libs / ".bin").mkdir()
        (libs / ".bin/test").symlink_to("../mod/run.js")
        (libs / "app").symlink_to(self.project / "packages/app")
        (libs / "outside").symlink_to(outside)
        (libs / "loop").symlink_to("loop")
        (libs / "other").symlink_to(self.project / "client")
        self.hydrate()
        self.assertEqual((outside / "dev.env").read_text(), "untouched")
        self.assertFalse((self.work / ".env").exists())
        self.assertFalse((self.work / "alias").exists())
        self.assertFalse((self.work / ".venv").exists())
        copied = self.work / "node_modules"
        self.assertFalse(os.path.lexists(copied / "outside"))
        self.assertFalse(os.path.lexists(copied / "loop"))
        self.assertFalse(os.path.lexists(copied / "other"))
        self.assertEqual((copied / "app/main.js").read_text(), "mini")
        self.assertTrue((copied / ".bin/test").samefile(copied / "mod/run.js"))
        (copied / ".bin/test").write_text("edited")
        self.assertEqual((libs / "mod/run.js").read_text(), "local")

    def test_non_clone_volume_preserves_modes_and_virtualenv_interpreter(self):
        host = self.put("host/python", self.home)
        host.chmod(0o755)
        link = self.project / ".venv/bin/python"
        link.parent.mkdir(parents=True)
        link.symlink_to(host)
        self.put(".env").chmod(0o600)
        with patch.object(inputs.mergekit, "_clone", return_value=-1):
            self.hydrate()
        python = self.work / ".venv/bin/python"
        self.assertFalse(python.samefile(host))
        self.assertTrue(os.access(python, os.X_OK))
        self.assertEqual((self.work / ".env").stat().st_mode & 0o777, 0o600)

    def test_invalid_destination_and_actionable_copy_error(self):
        alias = self.home / "alias"
        alias.symlink_to(self.project)
        for out in (alias, self.project, self.base, self.home):
            with self.subTest(out=out), self.assertRaises(ValueError):
                inputs.hydrate(self.project, self.base, out)
        self.put(".env")
        with patch.object(
            inputs, "_file", side_effect=OSError(errno.ENOSPC, "no space")
        ), self.assertRaisesRegex(RuntimeError, "Mac.*磁盘"):
            self.hydrate()
