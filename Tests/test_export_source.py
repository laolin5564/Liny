import plistlib
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import export_source as distribution  # noqa: E402


class SourcePackageTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.listing = self.root / distribution.MANIFEST
        self.names = ["README.md", "LICENSE", "tools/build.sh", "Resources/Info.plist", distribution.MANIFEST]
        for item in self.names:
            path = self.root / item
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(b"")
        self.listing.write_text("\n".join(self.names))
        (self.root / "Resources/Info.plist").write_bytes(
            plistlib.dumps({"CFBundleShortVersionString": "1.0.0"})
        )
        (self.root / "tools/build.sh").chmod(0o755)

    def test_local_only_manifest_with_modes_and_reproducible_archive(self):
        (self.root / "PhoneLink.json").write_text("outside the package")
        (self.root / "README.md").write_text("[build](tools/build.sh)")
        path, total = distribution.export(self.root)
        self.assertEqual(total, len(self.names))
        before = path.read_bytes()
        distribution.export(self.root)
        self.assertEqual(before, path.read_bytes())
        with zipfile.ZipFile(path) as package:
            self.assertNotIn("Liny-1.0.0/PhoneLink.json", package.namelist())
            self.assertTrue(package.getinfo("Liny-1.0.0/tools/build.sh").external_attr >> 16 & 0o111)

    def test_reject_unlisted_links_external_paths_private_files_and_credentials(self):
        (self.root / "alias").symlink_to("README.md")
        for name in ["../parent", "/etc/hosts", "alias", "Relay/private/key", "LICENSE", "file.key"]:
            self.listing.write_text("\n".join([*self.names, name]))
            with self.assertRaises(ValueError):
                distribution.sources(self.root)
        self.listing.write_text("\n".join(self.names))
        for text in ["[missing](../private.md)", "sk-" + "a" * 48]:
            (self.root / "README.md").write_text(text)
            with self.assertRaises(ValueError):
                distribution.sources(self.root)

    def test_actual_manifest_contains_all_core_sources_and_offline_checks(self):
        tree = distribution.ROOT
        records = set(distribution.sources(tree))
        for mask in ["Backend/*.py", "Backend/remote/*.pl", "Tests/test_*.py", "iOS/Liny/*.swift",
                     "Client/*.swift", "iOS/UnitTests/*.swift", "iOS/UITests/*.swift"]:
            for path in tree.glob(mask):
                if path.name == "CompanionTransport.swift" or not path.stem.isidentifier():
                    continue
                self.assertIn(path.relative_to(tree).as_posix(), records)
        for folder in ("Android", "Desktop/lib", "Desktop/renderer", "Desktop/test", "Desktop/pack"):
            for path in (tree / folder).rglob("*"):
                if (path.is_file() and not path.name.startswith(".") and not path.name.endswith(".pyc")
                        and path.name not in {"ui.js", "ui.js.LEGAL.txt"} and " " not in path.name):
                    self.assertIn(path.relative_to(tree).as_posix(), records)
        for name in ["Desktop/main.cjs","Desktop/preload.cjs","Desktop/package.json","Desktop/package-lock.json"]:
            self.assertIn(name, records)
