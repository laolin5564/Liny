"""Exercise packaging policy without reading a real signing identity."""

import hashlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import signing


class SigningTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.pin = root / "local-signing.sha1"
        self.app = root / "Liny.app"
        self.plist = self.app / "Contents/Info.plist"
        self.plist.parent.mkdir(parents=True)
        self.set_id("cn.laolin.minicode")
        self.enterContext(patch.object(signing, "PIN", self.pin))
        self.enterContext(patch.object(signing, "PUBLIC_KEY", root / "public-signing"))
        self.codesign = self.enterContext(patch.object(signing, "codesign"))

    def set_id(self, identifier):
        self.plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))

    def test_release_never_falls_back_to_adhoc(self):
        with self.assertRaises(ValueError):
            signing.sign(self.app)
        self.pin.write_text("-")
        with self.assertRaises(ValueError):
            signing.sign(self.app)
        with self.assertRaises(ValueError):
            signing.sign(self.app, "debug")
        self.codesign.assert_not_called()

    def test_public_build_uses_neither_the_local_identity_nor_adhoc(self):
        self.pin.write_text("ab" * 20)
        with self.assertRaisesRegex(ValueError, "从备份恢复"):
            signing.sign(self.app, "public")
        self.codesign.assert_not_called()

    def test_explicit_community_build_uses_stable_bundle_without_a_pin(self):
        signing.sign(self.app, "community")
        calls = [args for args, _ in self.codesign.call_args_list if "--sign" in args]
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[-1][calls[-1].index("--identifier") + 1], "cn.laolin.minicode")
        self.assertTrue(all(args[args.index("--sign") + 1] == "-" for args in calls))
        with self.assertRaises(ValueError):
            signing.verify(self.app)

    def test_qa_uses_distinct_identifiers_without_a_pin(self):
        self.set_id("cn.laolin.minicode.qa")
        signing.sign(self.app, "debug")
        signatures = [
            call.args for call in self.codesign.call_args_list if "--sign" in call.args
        ]
        self.assertEqual(
            [args[args.index("--identifier") + 1] for args in signatures],
            [
                "cn.laolin.minicode.qa.vision",
                "cn.laolin.minicode.qa.worker",
                "cn.laolin.minicode.qa",
            ],
        )
        self.assertTrue(
            all(args[args.index("--sign") + 1] == "-" for args in signatures)
        )

    def test_rejects_hash_bound_requirement_even_with_valid_outer_signature(self):
        self.pin.write_text("AB" * 20)
        ids = {
            "LinyVision": "cn.laolin.minicode.vision",
            "MiniEngine": "cn.laolin.minicode.worker",
            "Liny.app": "cn.laolin.minicode",
        }

        def output(*args):
            if args[0] != "--display":
                return ""
            name = args[-1].name
            if name == changed:
                return 'designated => cdhash H"' + "ff" * 20 + '"'
            return f'designated => identifier "{ids[name]}" and certificate root = H"{"ab" * 20}"'

        self.codesign.side_effect = output
        changed = None
        signing.verify(self.app)
        for changed in ids:
            with self.subTest(component=changed), self.assertRaisesRegex(
                ValueError, "签名要求"
            ):
                signing.verify(self.app)


@unittest.skipUnless(sys.platform == "darwin", "needs macOS code signing")
class PublicIdentityTests(unittest.TestCase):
    """Really sign two builds, with a throwaway certificate shaped like the public one."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        key = self.root / "public key"
        key.mkdir()
        self.password = "5e" * 24
        (key / "password").write_text(self.password + "\n")
        (self.root / "request").write_text(
            "[req]\ndistinguished_name = name\nx509_extensions = usage\nprompt = no\n"
            "[name]\nCN = Liny Test Signing\nO = Liny\n"
            "[usage]\nbasicConstraints = critical,CA:FALSE\nkeyUsage = critical,digitalSignature\n"
            "extendedKeyUsage = critical,codeSigning\n")
        self.ssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config", "request",
                 "-keyout", "key", "-out", "certificate")
        self.ssl("pkcs12", "-export", "-in", "certificate", "-inkey", "key",
                 "-passout", "pass:" + self.password, "-out", key / "identity.p12")
        pin = hashlib.sha1(self.ssl("x509", "-in", "certificate", "-outform", "der")).hexdigest()
        self.enterContext(patch.object(signing, "PUBLIC", pin))
        self.enterContext(patch.object(signing, "PUBLIC_KEY", key))

    def ssl(self, *args):
        return subprocess.run(["/usr/bin/openssl", *args], cwd=self.root, check=True, capture_output=True).stdout

    def app(self, build):
        app = self.root / build / "Liny.app"
        for name in ("Contents/MacOS/Liny", "Contents/Helpers/LinyVision", "Contents/Helpers/MiniEngine"):
            (app / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy("/usr/bin/true", app / name)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": signing.BUNDLE, "CFBundleExecutable": "Liny", "CFBundlePackageType": "APPL",
            "CFBundleVersion": build}))
        return app

    def test_builds_recognise_each_other_and_the_key_leaves_no_trace(self):
        def keychains():
            return subprocess.run([signing.SECURITY, "list-keychains"], check=True, capture_output=True).stdout

        before = keychains()
        first, second = self.app("1"), self.app("2")
        with patch.object(signing.subprocess, "run", wraps=subprocess.run) as run:
            signing.sign(first, "public")
        self.assertNotIn(self.password, str([call.args for call in run.call_args_list]))
        folder = Path(next(call.args[0] for call in run.call_args_list if "--keychain" in call.args[0])[3]).parent
        self.assertFalse(folder.exists())
        self.assertEqual(keychains(), before)
        with patch.object(signing, "codesign", side_effect=ValueError("signing stopped")):
            with self.assertRaisesRegex(ValueError, "signing stopped"):
                signing.sign(second, "public")
        self.assertEqual(keychains(), before)
        signing.sign(second, "public")
        signing.compare(first, second, "public")
        signing.sign(second, "community")
        with self.assertRaises(ValueError):
            signing.verify(second, "public")


if __name__ == "__main__":
    unittest.main()
