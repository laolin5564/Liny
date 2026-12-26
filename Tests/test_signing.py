"""Exercise packaging policy without reading a real signing identity."""

import plistlib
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
            signing.sign(self.app, debug=True)
        self.codesign.assert_not_called()

    def test_explicit_community_build_uses_stable_bundle_without_a_pin(self):
        signing.sign(self.app, community=True)
        calls = [args for args, _ in self.codesign.call_args_list if "--sign" in args]
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[-1][calls[-1].index("--identifier") + 1], "cn.laolin.minicode")
        self.assertTrue(all(args[args.index("--sign") + 1] == "-" for args in calls))
        with self.assertRaises(ValueError):
            signing.verify(self.app)

    def test_qa_uses_distinct_identifiers_without_a_pin(self):
        self.set_id("cn.laolin.minicode.qa")
        signing.sign(self.app, debug=True)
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
