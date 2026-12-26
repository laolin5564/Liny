"""Exercise the discover IPC command and catalog using synthetic provider indexes."""

import json
import os
import sys
import threading
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch
from uuid import UUID, uuid4

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine

discovery = engine.discovery


def record(*paths, **fields):
    return (
        dict(
            native=str(uuid4()),
            title="示例对话",
            paths=list(map(str, paths)),
            updated=123,
        )
        | fields
    )


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.store = self.home / "Library"
        self.project = self.home / "示例项目"
        self.project.mkdir()
        self.codex_home = self.home / "custom-codex"
        self.enterContext(
            patch.dict(os.environ, HOME=str(self.home), CODEX_HOME=str(self.codex_home))
        )
        mini = FakeMini()
        self.providers = {
            "codex": self.enterContext(
                patch.object(discovery.discover_codex, "discover", return_value=[])
            ),
            "agy": self.enterContext(
                patch.object(discovery.discover_agy, "discover", return_value=[])
            ),
            "claude": Mock(return_value=[]),
        }
        mini.discover_sessions = self.providers["claude"]
        self.client = Probe(self.store, mini)
        self.addCleanup(self.client.stop)

    def results(self):
        self.client.idle()
        events = self.client.history
        self.assertCountEqual([e["source"] for e in events], ["codex", "agy", "claude"])
        self.assertTrue(all(e["kind"] == "discovery" for e in events))
        self.assertFalse(self.client.transport.attempts)
        self.assertFalse(list(self.client.runs.iterdir()))
        return {e["source"]: e for e in events}

    def test_discover_returns_local_sources_while_mini_is_pending(self):
        gate = threading.Event()

        def wait_for_mini():
            if not gate.wait(5):
                raise TimeoutError("mini did not receive the test signal")
            return []

        self.providers["claude"].side_effect = wait_for_mini
        self.providers["codex"].return_value = [
            record(self.project, native="", title="项目")
        ]
        self.providers["agy"].return_value = [record(self.project)]
        try:
            self.client.command({"op": "discover"})
            self.client.wait(lambda: len(self.client.history) >= 2)
            self.assertCountEqual(
                [e["source"] for e in self.client.history], ["codex", "agy"]
            )
        finally:
            gate.set()
        events = self.results()
        self.assertEqual(events["claude"]["records"], [])
        self.assertEqual(events["codex"]["records"][0]["title"], "项目")
        self.assertEqual(
            events["agy"]["records"][0]["folders"][0]["path"], str(self.project)
        )
        self.assertFalse(self.client.turns)
        self.providers["codex"].assert_called_once_with(self.codex_home)
        self.providers["agy"].assert_called_once_with(self.home)
        self.providers["claude"].assert_called_once_with()

    def test_one_failed_provider_is_isolated_and_diagnostics_stay_private(self):
        for source, failing in self.providers.items():
            with self.subTest(source=source):
                self.client.history.clear()
                for provider in self.providers.values():
                    provider.return_value = [record()]
                    provider.side_effect = None
                failing.side_effect = OSError("private-diagnostic")
                self.client.command({"op": "discover"})
                events = self.results()
                self.assertNotIn("private-diagnostic", json.dumps(events))
                error = events.pop(source)
                self.assertEqual(error["message"], discovery.ERRORS[source])
                self.assertNotIn("records", error)
                self.assertTrue(all(len(e["records"]) == 1 for e in events.values()))

    def test_store_and_its_symlinks_are_not_projects_but_own_links_restore_the_original(
        self,
    ):
        stage = self.client.runs / uuid4().hex / "base"
        stage.mkdir(parents=True)
        alias = self.home / "副本链接"
        alias.symlink_to(stage)
        original = record(stage, projectName="项目")
        sid = uuid4().hex
        self.client.turns["fixture"] = dict(
            sid=sid,
            native=original["native"],
            project=str(self.project),
            provider="codex",
            _initialized=True,
            prompt="private-prompt",
        )
        self.providers["codex"].return_value = [
            original,
            record(self.store, stage, alias, native=""),
        ]
        self.providers["agy"].return_value = [original, record(alias, native="")]
        self.client.command({"op": "discover"})
        self.client.idle()
        self.assertNotIn("private-prompt", json.dumps(self.client.history))
        self.assertEqual(list(stage.iterdir()), [])
        events = {e["source"]: e["records"] for e in self.client.history}
        (linked,) = events["codex"]
        (unlinked,) = events["agy"]
        self.assertEqual(linked["linked"], sid)
        self.assertEqual([p["path"] for p in linked["folders"]], [str(self.project)])
        self.assertIsNone(unlinked["linked"])
        self.assertFalse(unlinked["folders"])

    def test_matching_local_and_remote_paths_do_not_establish_a_link(self):
        row = record(self.project, origin="Mac mini")
        self.providers["agy"].return_value = [row | {"origin": "CLI"}]
        self.providers["claude"].return_value = [row]
        self.client.command({"op": "discover"})
        events = self.results()
        for source in ("agy", "claude"):
            (item,) = events[source]["records"]
            (folder,) = item["folders"]
            self.assertIsNone(item["linked"])
            self.assertEqual(folder["path"], str(self.project))
            self.assertEqual(folder["remote"], source == "claude")
            self.assertEqual(folder["available"], source == "agy")

    def test_claude_links_only_a_unique_initialized_turn_in_the_matching_workspace(
        self,
    ):
        sid = uuid4().hex
        native = str(UUID(sid))
        workspace = f"/fake/.local/share/minicode/v1/sessions/{sid}/workspace"
        item = record(workspace, native=native, origin="Liny 副本")
        turn = dict(
            sid=sid, native=native, project=str(self.project), _initialized=True
        )
        (linked,) = discovery.catalog("claude", [item], self.store, [turn, turn])
        self.assertEqual(linked["linked"], sid)
        (folder,) = linked["folders"]
        self.assertEqual(folder["path"], str(self.project))
        self.assertFalse(folder["remote"])
        self.assertTrue(folder["available"])
        for reason, candidate, turns in (
            ("other provider", item, [turn | {"provider": "agy"}]),
            ("wrong origin", item | {"origin": "Mac mini"}, [turn]),
            ("unconfirmed", item, [turn | {"_initialized": False}]),
            ("different session", item, [turn | {"sid": uuid4().hex}]),
            ("ambiguous", item, [turn, turn | {"project": str(self.home)}]),
            (
                "wrong workspace",
                item | {"paths": [workspace.replace(sid, uuid4().hex)]},
                [turn],
            ),
            ("missing workspace", item | {"paths": []}, [turn]),
            ("workspace child", item | {"paths": [workspace + "/sub"]}, [turn]),
            (
                "ccmini job",
                record("/fake/.local/share/ccmini/jobs/x", origin="Mac mini"),
                [],
            ),
        ):
            with self.subTest(reason=reason):
                (fallback,) = discovery.catalog(
                    "claude", [candidate], self.store, turns
                )
                self.assertIsNone(fallback["linked"])
                self.assertFalse(fallback["folders"])
                self.assertEqual(fallback["native"], candidate["native"])

    def test_generated_and_invalid_directories_keep_only_the_session(self):
        scratch = self.home / "LocalSessions" / "temp"
        scratch.mkdir(parents=True)
        file = self.home / "ordinary-file"
        file.touch()
        missing = self.home / "missing"
        (agy,) = discovery.catalog(
            "agy", [record(scratch, file, missing)], self.store, []
        )
        self.assertFalse(agy["folders"])
        self.assertEqual(len(agy["paths"]), 3)
        cwd = record(self.project)
        (automatic,) = discovery.catalog("codex", [cwd], self.store, [])
        self.assertFalse(automatic["folders"])
        (terminal,) = discovery.catalog(
            "codex", [cwd | {"origin": "CLI"}], self.store, []
        )
        self.assertEqual(terminal["folders"][0]["path"], str(self.project))
        (self.project / ".git").mkdir()
        (repo,) = discovery.catalog("codex", [cwd], self.store, [])
        self.assertTrue(repo["folders"][0]["available"])
        (saved,) = discovery.catalog(
            "codex", [record(missing, native="")], self.store, []
        )
        self.assertFalse(saved["folders"][0]["available"])

    def test_canonical_ids_and_projectless_chats(self):
        chat = record(
            paths=[None, "relative", "/broken\0path"], title=" ", updated=float("nan")
        )
        records = [
            None,
            {},
            chat,
            record(native=UUID(chat["native"]).hex.upper()),
            record(native="malformed-id"),
            record(native=""),
        ]
        for source in self.providers:
            with self.subTest(source=source):
                (result,) = discovery.catalog(source, records, self.store, [])
                self.assertEqual(result["native"], chat["native"])
                self.assertEqual(result["title"], "未命名会话")
                self.assertEqual(result["updated"], 0)
                self.assertEqual(result["paths"], [])
                self.assertEqual(result["folders"], [])
