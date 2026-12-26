"""Synthetic Antigravity headers. Never open a real user's home in these tests."""

import json
import sqlite3
import sys
import unittest
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from discover_agy import discover


def _id(n):
    return str(uuid.UUID(int=n))


class AntigravityDiscoveryTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.cli = self.home / ".gemini/antigravity-cli"
        self.desktop = self.home / ".gemini/antigravity"
        self.ide = self.home / ".gemini/antigravity-ide"

    def database(self, folder, schema="conversation_id TEXT, title TEXT"):
        folder.mkdir(parents=True, exist_ok=True)
        db = sqlite3.connect(folder / "conversation_summaries.db")
        self.addCleanup(db.close)
        db.execute(f"CREATE TABLE conversation_summaries ({schema})")
        return db

    def test_live_wal_header_title_and_multiple_uris_without_body_reads(self):
        db = self.database(
            self.cli,
            "conversation_id TEXT, title TEXT, workspace_uris TEXT, "
            "last_modified_time DATETIME, step_count INTEGER, preview TEXT",
        )
        db.execute("PRAGMA journal_mode=WAL")
        folder = self.home / "已移走 #2"
        uris = [
            folder.as_uri(),
            "file://localhost/tmp/a%20b",
            folder.as_uri(),
            "file://other-host/not/local",
            "https://example.invalid",
            "file:///bad%00",
            None,
        ]
        db.execute(
            "INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?)",
            (_id(1), "", json.dumps(uris), "2025-01-01 08:00:00+08:00", 2, "正文"),
        )
        db.execute(
            "CREATE TABLE conversations_fts "
            "(conversation_id, chunk_index, title, project, user_body, agent_body)"
        )
        db.executemany(
            "INSERT INTO conversations_fts VALUES (?,?,?,?,?,?)",
            [
                (_id(1), -1, "   本机\n会话  ", "桌面项目", "", ""),
                (_id(1), 0, "非标题行", "", "用户内容", "智能体内容"),
            ],
        )
        db.commit()
        self.assertTrue((self.cli / "conversation_summaries.db-wal").is_file())
        connect = sqlite3.connect
        columns = set()

        def watch(*args, **kwargs):
            connection = connect(*args, **kwargs)

            def authorize(action, table, column, name, source):
                if action == sqlite3.SQLITE_READ:
                    columns.add(column)
                return sqlite3.SQLITE_OK

            connection.set_authorizer(authorize)
            return connection

        with patch("sqlite3.connect", watch):
            self.assertEqual(
                discover(self.home),
                [
                    dict(
                        native=_id(1),
                        title="本机 会话",
                        origin="CLI",
                        updated=1735689600,
                        paths=[str(folder), "/tmp/a b"],
                        projectName="桌面项目",
                    )
                ],
            )
        self.assertTrue(columns.isdisjoint({"preview", "user_body", "agent_body"}))

    def test_owning_index_overrides_mirrors_and_excludes_empty_and_child_sessions(self):
        desktop = self.database(self.desktop)
        desktop.executemany(
            "INSERT INTO conversation_summaries VALUES (?,?)",
            [(_id(i), "副本") for i in range(1, 7)],
        )
        desktop.commit()
        cli = self.database(
            self.cli,
            "conversation_id, title, step_count, non_top_level, nesting_depth, "
            "parent_conversation_id, spawner_conversation_id, app_data_dir",
        )
        cli.executemany(
            "INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?)",
            [
                (_id(1), "主会话", 3, 0, 0, "", "", str(self.cli)),
                (_id(2), "空会话", 0, 0, 0, "", "", str(self.cli)),
                (_id(3), "子会话", 2, 1, 0, "", "", str(self.cli)),
                (_id(4), "子会话", 2, 0, 1, "", "", str(self.cli)),
                (_id(5), "子会话", 2, 0, 0, _id(1), "", str(self.cli)),
                (_id(6), "子会话", 2, 0, 0, "", _id(1), str(self.cli)),
                (_id(7), "CLI 副本", 2, 0, 0, "", "", ""),
            ],
        )
        cli.commit()
        desktop.execute(
            "INSERT INTO conversation_summaries VALUES (?,?)", (_id(7), "桌面")
        )
        desktop.commit()
        for number, root, suffix in ((1, self.cli, "db"), (7, self.desktop, "pb")):
            folder = root / "conversations"
            folder.mkdir()
            (folder / f"{_id(number)}.{suffix}").touch()
        self.assertEqual({r["title"] for r in discover(self.home)}, {"主会话", "桌面"})

    def test_minimal_schema_malformed_rows_and_titles(self):
        db = self.database(
            self.ide, "conversation_id, title, workspace_uris, last_modified_time"
        )
        db.executemany(
            "INSERT INTO conversation_summaries VALUES (?,?,?,?)",
            [
                ("bad", "非法编号", None, 5),
                (_id(1), "长" * 150, "broken {", 42),
                (_id(2), "", None, "no time"),
            ],
        )
        db.commit()
        rows = discover(self.home)
        self.assertEqual([r["title"] for r in rows], ["长" * 119 + "…", "未命名会话"])
        self.assertEqual([r["updated"] for r in rows], [42, 0])
        self.assertTrue(all(r["origin"] == "IDE" and not r["paths"] for r in rows))

    def test_archives_in_either_index_and_older_text_flags(self):
        db = self.database(
            self.desktop, "conversation_id, title, archived, non_top_level"
        )
        db.executemany(
            "INSERT INTO conversation_summaries VALUES (?,?,?,?)",
            [
                (_id(1), "已归档", 1, 0),
                (_id(2), "已归档", 0, 0),
                (_id(3), "已打开", "0", "false"),
            ],
        )
        db.execute("CREATE TABLE conversations_fts (conversation_id, archived)")
        db.execute("INSERT INTO conversations_fts VALUES (?,1)", (_id(2),))
        db.commit()
        self.assertEqual([r["title"] for r in discover(self.home)], ["已打开"])

    def test_ide_folder_without_session_and_duplicate_workspace(self):
        storage = (
            self.home / "Library/Application Support/Antigravity/User/workspaceStorage"
        )
        for n, name in enumerate(("甲", "甲", "乙")):
            folder = storage / str(n)
            folder.mkdir(parents=True)
            uri = (self.home / name).as_uri()
            (folder / "workspace.json").write_text(json.dumps({"folder": uri}))
        db = self.database(self.desktop, "conversation_id, title, workspace_uris")
        db.execute(
            "INSERT INTO conversation_summaries VALUES (?,?,?)",
            (_id(1), "相关会话", (self.home / "乙").as_uri()),
        )
        db.commit()
        rows = discover(self.home)
        self.assertEqual(
            [(r["native"], r["title"]) for r in rows],
            [("", "甲"), (_id(1), "相关会话")],
        )

    def test_missing_uninitialized_corrupt_and_partial_sources(self):
        self.assertEqual(discover(self.home), [])
        self.ide.mkdir(parents=True)
        (self.ide / "conversation_summaries.db").touch()
        self.assertEqual(discover(self.home), [])
        self.cli.mkdir()
        (self.cli / "conversation_summaries.db").write_bytes(b"not sqlite")
        with self.assertRaisesRegex(RuntimeError, "Antigravity"):
            discover(self.home)
        db = self.database(self.desktop)
        db.execute(
            "INSERT INTO conversation_summaries VALUES (?,?)", (_id(1), "仍可读")
        )
        db.commit()
        self.assertEqual([r["title"] for r in discover(self.home)], ["仍可读"])
