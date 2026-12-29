"""Publish to a temporary folder. No SSH host, signing identity or network is used."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import update  # noqa: E402

URL = "https://updates.example.test/liny/"


class PublishTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.server = self.root / "server with space"
        for name in ("public", "incoming", "backups"):
            (self.server / name).mkdir(parents=True)
        self.config = self.root / "update.json"
        self.config.write_text(json.dumps({"url": URL, "ssh": "nas", "path": str(self.server)}))
        self.archive = self.root / "Liny.zip"
        self.archive.write_bytes(b"signed archive")
        self.info = {"CFBundleVersion": "37", "CFBundleShortVersionString": "2.3.0",
                     "LSMinimumSystemVersion": "14.0", "LinyUpdateURL": URL}
        self.enterContext(patch.object(update, "CONFIG", self.config))
        self.inspected = []
        self.enterContext(patch.object(update, "inspect", lambda *args: self.inspected.append(args) or self.info))
        self.enterContext(patch.object(update, "fetch", self.fetch))
        self.real_run = subprocess.run
        self.enterContext(patch.object(update.subprocess, "run", self.ssh))
        self.public = self.server / "public"

    def fetch(self, url):
        file = self.public / url.removeprefix(URL)
        return file.read_bytes() if file.is_file() else None

    def ssh(self, args, **options):
        self.assertEqual(args[0], "ssh")
        self.assertEqual(args[-2], "nas")
        command = args[-1].replace("python3", sys.executable, 1)
        return self.real_run(["/bin/sh", "-c", command], **options)

    def live(self):
        return json.loads((self.public / "latest.json").read_bytes())

    def test_first_release_then_upgrade_keeps_the_previous_manifest(self):
        first = update.publish(self.archive, " 首个版本 \n")
        sha = hashlib.sha256(b"signed archive").hexdigest()
        self.assertEqual((first["sha256"], first["size"], first["notes"]), (sha, 14, "首个版本"))
        self.assertEqual(self.live(), first)
        self.assertEqual((self.public / f"{sha}.zip").read_bytes(), b"signed archive")
        self.assertEqual((self.public / f"{sha}.zip").stat().st_mode & 0o777, 0o644)
        self.info["CFBundleVersion"] = "37.1"
        self.archive.write_bytes(b"next")
        update.publish(self.archive, "修复")
        self.assertEqual(self.live()["build"], "37.1")
        backups = list((self.server / "backups").iterdir())
        self.assertEqual([json.loads(file.read_bytes()) for file in backups], [first])
        self.assertEqual(list((self.server / "incoming").iterdir()), [])

    def test_same_or_older_build_and_empty_notes_are_refused(self):
        update.publish(self.archive, "说明")
        for build in ("37", "37.0", "36", "bad"):
            self.info["CFBundleVersion"] = build
            with self.subTest(build), self.assertRaises(ValueError):
                update.publish(self.archive, "说明")
        self.info["CFBundleVersion"] = "38"
        with self.assertRaises(ValueError):
            update.publish(self.archive, " \n")
        self.assertEqual(self.live()["build"], "37")

    def test_dry_run_and_unreadable_archive_leave_the_live_version_alone(self):
        update.publish(self.archive, "说明", dry_run=True)
        self.assertEqual(list(self.public.iterdir()), [])
        with patch.object(update, "fetch", lambda url: None), self.assertRaisesRegex(ValueError, "没有改动"):
            update.publish(self.archive, "说明")
        self.assertFalse((self.public / "latest.json").exists())

    def test_concurrent_publish_and_damaged_upload_are_detected(self):
        update.publish(self.archive, "说明")
        path = str(self.server)
        with self.assertRaisesRegex(ValueError, "已被更新"):
            update.store("nas", path, "manifest", "a" * 64, "none", "now", b"{}")
        with self.assertRaisesRegex(ValueError, "校验不一致"):
            update.store("nas", path, "archive", "a" * 64, "none", "now", b"cut")
        self.assertEqual(self.live()["build"], "37")
        self.assertEqual(len(list(self.public.iterdir())), 2)

    def test_github_manifest_needs_no_server_and_names_its_own_release(self):
        self.config.unlink()
        archive = self.root / "Liny-2.3.0-macOS-arm64.zip"
        archive.write_bytes(b"public archive")
        release = update.github(archive, " 说明 \n")
        self.assertEqual(self.inspected, [(archive, update.address("public"), "public")])
        self.assertEqual(release["url"], "https://github.com/laolin5564/Liny/releases/download/v2.3.0/" + archive.name)
        self.assertEqual((release["build"], release["size"], release["notes"]), ("37", 14, "说明"))
        self.assertEqual(release["sha256"], hashlib.sha256(b"public archive").hexdigest())
        self.assertRegex(release["desktop"], r"^\d+\.\d+\.\d+$")
        with patch.object(update, "fetch", lambda url: update.encode(release)):
            with self.assertRaisesRegex(ValueError, "构建号须更大"):
                update.github(archive, "说明")
            self.info["CFBundleVersion"] = "38"
            self.assertEqual(update.github(archive, "说明")["build"], "38")

    def test_config_requires_a_plain_https_address(self):
        self.assertEqual(update.config()[0], URL)
        for url in ("http://a.test/", "https://a.test/x", "https://user@a.test/", "https://a.test/?q/"):
            self.config.write_text(json.dumps({"url": url, "ssh": "nas", "path": "/srv"}))
            with self.subTest(url), self.assertRaises(ValueError):
                update.config()
        for host in ("-oProxyCommand=x", "a b", ""):
            self.config.write_text(json.dumps({"url": URL, "ssh": host, "path": "/srv"}))
            with self.subTest(host), self.assertRaises(ValueError):
                update.config()
        self.config.unlink()
        with self.assertRaises(ValueError):
            update.config()


if __name__ == "__main__":
    unittest.main()
