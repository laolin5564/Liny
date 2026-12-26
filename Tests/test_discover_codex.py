"""Synthetic Codex indexes only, including an uncheckpointed desktop WAL."""

import sqlite3
import sys
import unittest
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from discover_codex import discover


class CodexDiscoveryTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "fixture #测试?"
        self.root.mkdir()
        self.index = self.root / "state_10.sqlite"

    def create(self):
        db = sqlite3.connect(self.index)
        self.addCleanup(db.close)
        db.executescript("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE projects(id TEXT, name TEXT, position INTEGER, updated_at_ms INTEGER);
            CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);
            CREATE TABLE thread_spawn_edges(child_thread_id TEXT);
            CREATE TABLE threads(
                id TEXT, source TEXT, thread_source TEXT, cwd TEXT, project_id TEXT,
                name TEXT, title TEXT, updated_at INTEGER, updated_at_ms INTEGER,
                archived INTEGER, archived_at INTEGER, agent_role TEXT, agent_path TEXT,
                agent_nickname TEXT, attached_thread_parent_id TEXT,
                has_user_event INTEGER DEFAULT 0, first_user_message TEXT DEFAULT 'private-body'
            );
        """)
        return db

    def add(self, db, **values):
        row = dict(id=str(uuid4()), source="vscode", thread_source="user")
        row.update(values)
        db.execute(
            f"INSERT INTO threads ({','.join(row)}) VALUES ({','.join('?' for _ in row)})",
            tuple(row.values()),
        )
        return row["id"]

    def test_multiple_roots_missing_paths_unicode_and_projectless(self):
        db = self.create()
        db.executescript("""
            INSERT INTO projects VALUES ('a', '示例项目', 1, 2250), ('b', '主文件夹', 2, 0);
            INSERT INTO project_roots VALUES
                ('a', 2, '/fake/second'), ('a', 1, '/fake/café'), ('a', 3, '/fake/second'),
                ('a', 4, 'relative'), ('b', 1, '/fake');
        """)
        exact = self.add(
            db,
            cwd="/fake/cafe\u0301/",
            name="会话名",
            title="ignored",
            updated_at=1,
            updated_at_ms=3456,
        )
        explicit = self.add(
            db, project_id="a", cwd="relative", title="旧标题\nprivate-body"
        )
        free = self.add(db, source="cli", cwd="/fake/other", updated_at=123)
        db.commit()
        before = self.index.read_bytes()
        rows = discover(self.root)
        self.assertEqual(self.index.read_bytes(), before)
        self.assertEqual(len(rows), 5)
        project = rows[0]
        self.assertEqual(project["native"], "")
        self.assertEqual(project["paths"], ["/fake/café", "/fake/second"])
        self.assertEqual(project["updated"], 2.25)
        by_id = {r["native"]: r for r in rows if r["native"]}
        self.assertEqual(by_id[exact]["projectName"], "示例项目")
        self.assertEqual(by_id[exact]["title"], "会话名")
        self.assertEqual(by_id[exact]["updated"], 3.456)
        self.assertEqual(by_id[explicit]["paths"], project["paths"])
        self.assertEqual(by_id[explicit]["title"], "旧标题")
        self.assertEqual(by_id[free]["origin"], "CLI")
        self.assertEqual(by_id[free]["paths"], ["/fake/other"])
        self.assertEqual(by_id[free]["updated"], 123)
        self.assertNotIn("projectName", by_id[free])
        self.assertNotIn("private-body", str(rows))

    def test_internal_threads_are_excluded(self):
        db = self.create()
        for hidden in (
            dict(archived=1),
            dict(archived_at=50),
            dict(source="exec"),
            dict(source='{"subagent":"spawn"}'),
            dict(thread_source="subagent"),
            dict(thread_source="automation"),
            dict(thread_source="guardian_review"),
            dict(agent_role="worker"),
            dict(agent_nickname="agent"),
            dict(agent_path="/worker"),
            dict(attached_thread_parent_id="parent"),
            dict(id="not-a-uuid"),
            dict(cwd="/tmp/Liny-edits-abcd/workspace"),
        ):
            self.add(db, **hidden)
        child = self.add(db)
        db.execute("INSERT INTO thread_spawn_edges VALUES (?)", (child,))
        visible = self.add(db, thread_source=None)
        db.commit()
        self.assertEqual([r["native"] for r in discover(self.root)], [visible])

    def test_older_schema_and_label_fallback(self):
        (self.root / "state_9.sqlite").write_bytes(b"old")
        (self.root / "state_10.sqlite.bak").write_bytes(b"backup")
        with closing(sqlite3.connect(self.index)) as db:
            db.execute("CREATE TABLE threads(id TEXT, title TEXT, updated_at INTEGER)")
            db.executemany(
                "INSERT INTO threads VALUES (?, ?, 43)",
                [
                    (str(uuid4()), "<environment_context>private"),
                    (str(uuid4()), "# AGENTS.md instructions for private"),
                    (str(uuid4()), "示" * 5000 + "private"),
                    (str(uuid4()), "  保留  第一行\nprivate"),
                ],
            )
            db.commit()
        rows = discover(self.root)
        self.assertCountEqual(
            [r["title"] for r in rows],
            ["Codex 对话"] * 2 + ["示" * 119 + "…", "保留 第一行"],
        )
        self.assertTrue(all(r["updated"] == 43 and r["paths"] == [] for r in rows))

    def test_missing_and_invalid_database(self):
        self.assertEqual(discover(self.root), [])
        self.assertFalse(self.index.exists())
        self.index.write_bytes(b"broken database")
        with self.assertRaises(sqlite3.DatabaseError):
            discover(self.root)

    def test_closed_wal_index_does_not_gain_sidecars(self):
        db = self.create()
        native = self.add(db, title="演示", cwd="/fake/Liny-edits-example")
        db.commit()
        db.close()
        self.assertEqual([row["native"] for row in discover(self.root)], [native])
        self.assertEqual(list(self.root.iterdir()), [self.index])
