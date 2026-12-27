import hashlib
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import release_source as release  # noqa: E402


class ReleaseSourceTests(unittest.TestCase):
    def setUp(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.root, self.snapshot, self.manifest = base / "repo", base / "snapshot", base / "inputs.sha256"
        public = ["README.md", "LICENSE", "tools/build.sh", "Resources/Info.plist", "tools/source-files.txt"]
        self.inputs = public + ["Client/New.swift", "Backend/new.py", "Tests/test_new.py",
                                "Resources/QuotaLogos/QuotaExample.svg", "tools/hooks/hook-new.py"]
        self.ignored = [".dist/old.swift", ".build/old.py", "Backend/__pycache__/old.py",
                        "Desktop/node_modules/demo/index.js", "Client/New 2.swift"]
        for name in self.inputs + self.ignored:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        (self.root / "tools/source-files.txt").write_text("\n".join(public))
        self.stamp = release.capture(self.root, self.snapshot, self.manifest)

    def test_captures_local_sources_tests_and_artwork_beyond_public_listing(self):
        self.assertEqual(self.stamp, hashlib.sha256(self.manifest.read_bytes()).hexdigest())
        for name in self.inputs:
            self.assertEqual((self.snapshot / name).read_bytes(), (self.root / name).read_bytes())
        for name in self.ignored:
            self.assertFalse((self.snapshot / name).exists(), name)
        release.verify(self.root, self.stamp)
        release.verify(self.snapshot, self.stamp)

    def test_same_size_edit_with_restored_timestamp_does_not_change_snapshot(self):
        path = self.root / "Backend/new.py"
        before, stat = path.read_bytes(), path.stat()
        path.write_bytes(b"x" * len(before))
        os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns))
        with self.assertRaises(ValueError):
            release.verify(self.root, self.stamp)
        self.assertEqual((self.snapshot / "Backend/new.py").read_bytes(), before)
        release.verify(self.snapshot, self.stamp)

    def test_detects_added_or_deleted_sources_and_changed_snapshot_test(self):
        extra = self.root / "Client/Added.swift"
        extra.touch()
        with self.assertRaises(ValueError):
            release.verify(self.root, self.stamp)
        extra.unlink()
        release.verify(self.root, self.stamp)
        (self.root / "Resources/QuotaLogos/QuotaExample.svg").unlink()
        with self.assertRaises(ValueError):
            release.verify(self.root, self.stamp)
        release.verify(self.snapshot, self.stamp)
        (self.snapshot / "Tests/test_new.py").write_text("changed")
        with self.assertRaises(ValueError):
            release.verify(self.snapshot, self.stamp)
