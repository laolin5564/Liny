"""Offline tests for the official agy usage adapter."""

import json
import os
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import quota_agy as agy


def response(*buckets):
    return json.dumps(
        {
            "status": "SUCCESS",
            "response": "private account: private@example.invalid",
            "command": {
                "name": "usage",
                "data": {"groups": [{"buckets": list(buckets)}]},
            },
        },
        indent=2,
    )


class AntigravityQuotaTests(unittest.TestCase):
    def run_fake(self, raw, code=0):
        with patch.object(agy.cli, "_binary", return_value="/fake/agy"), patch.object(
            agy.cli, "_execute", return_value=(code, raw.encode())
        ) as execute:
            result = agy.read()
            args, kwargs = execute.call_args
            self.assertEqual(args[0], ["/fake/agy", "usage", "--json"])
            self.assertEqual(args[1], Path.home())
            self.assertGreater(kwargs["timeout"], 0)
            self.assertNotIn("private", json.dumps(result))
            return result

    def test_shared_buckets_order_and_units(self):
        blob = response(
            {"id": "3p-weekly", "remaining_fraction": 1},
            {"id": "3p-5h", "remaining_fraction": 0.2},
            {
                "id": "gemini-weekly",
                "remaining_fraction": 0,
                "reset_time": "2026-01-01T08:00:00.500+08:00",
            },
            {
                "id": "gemini-5h",
                "description": "private data",
                "remaining_fraction": 0.9589288234710693,
                "reset_time": "2026-01-01T00:00:00Z",
            },
        )
        result = self.run_fake("warning\n" + blob)
        self.assertEqual(result["status"], "ok")
        rows = result["windows"]
        self.assertEqual(
            [r["label"] for r in rows],
            [
                "Gemini · 5 小时",
                "Gemini · 每周",
                "Claude / GPT · 5 小时",
                "Claude / GPT · 每周",
            ],
        )
        self.assertEqual([r["remaining"] for r in rows], [95.89, 0, 20, 100])
        self.assertEqual(rows[0]["resetsAt"], 1767225600)
        self.assertEqual(rows[1]["resetsAt"], rows[0]["resetsAt"])
        self.assertNotIn("resetsAt", rows[2])
        self.assertIn("共享", rows[3]["detail"])

    def test_missing_data_and_invalid_fraction_are_never_guessed(self):
        for value in (True, None, -0.2, 1.01, "0.3", float("nan")):
            blob = response(
                {
                    "id": "gemini-5h",
                    "remaining_fraction": value,
                    "reset_time": "2026-01-01T00:00:00Z",
                },
                {
                    "id": "3p-weekly",
                    "remaining_fraction": 0.5,
                    "reset_time": "2026-01-01T00:00:00",
                },
                {"id": "private-id", "remaining_fraction": 0.25},
                {"id": "gemini-weekly", "reset_time": "invalid"},
                None,
            )
            rows = self.run_fake(blob)["windows"]
            self.assertEqual(len(rows), 2)
            self.assertNotIn("remaining", rows[0])
            self.assertNotIn("resetsAt", rows[1])

    def test_error_shapes_and_redaction(self):
        for raw in ("", "{", "[]", '{"status":"SUCCESS","command":null}', response()):
            self.assertEqual(self.run_fake(raw)["status"], "unavailable")
        for text in ("Not signed in", "Please run agy login", "UNAUTHENTICATED"):
            self.assertEqual(self.run_fake(text + " private", 1)["status"], "login")
        self.assertEqual(self.run_fake(response(), 1)["windows"], [])
        with patch.object(agy.cli, "_binary", side_effect=agy.PublicError("private")):
            self.assertEqual(agy.read()["status"], "missing")
        with patch.object(agy.cli, "_binary", return_value="/fake/agy"), patch.object(
            agy.cli, "_execute", side_effect=agy.PublicError("private")
        ):
            result = agy.read()
            self.assertEqual(result["status"], "unavailable")
            self.assertNotIn("private", result["message"])

    def test_actual_cli_boundary_with_synthetic_binary(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / ".local/bin/agy"
            path.parent.mkdir(parents=True)
            output = response({"id": "gemini-weekly", "remaining_fraction": 0.18})
            path.write_text(
                "#!/bin/sh\n"
                'test "$*" = "usage --json" || exit 2\n'
                'test -z "$GOOGLE_API_KEY$ANTIGRAVITY_API_KEY" || exit 3\n'
                'echo "private warning" >&2\n'
                "cat <<'END'\n" + output + "\nEND\n"
            )
            path.chmod(0o700)
            with patch.dict(
                os.environ,
                {
                    "HOME": tmp,
                    "GOOGLE_API_KEY": "private",
                    "ANTIGRAVITY_API_KEY": "private",
                },
            ):
                result = agy.read()
            self.assertEqual(result["windows"][0]["remaining"], 18)
            self.assertNotIn("private", json.dumps(result))


if __name__ == "__main__":
    unittest.main()
