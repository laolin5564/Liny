"""Deletion affects only the selected local conversation. All workers are offline fakes."""

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, block_call, engine, uid


class SessionDeletionTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.project = root / "项目"
        self.project.mkdir()
        (self.project / "example").write_text("保留")
        self.store = root / "记录"
        self.sid = uid()
        self.mini = FakeMini()
        self.start()

    def start(self):
        self.client = Probe(self.store, self.mini)
        self.addCleanup(self.client.stop)

    def send(self, *, hold=False, **fields):
        msg = dict(
            op="send", sid=self.sid, jid=uid(), prompt="测试", mode="ask", project=str(self.project)
        ) | fields
        if hold:
            self.mini.hold_from[msg["jid"]] = 0
        self.client.command(msg)
        return msg["jid"]

    def delete(self):
        self.client.command(dict(op="deleteSession", sid=self.sid))

    @property
    def ack(self):
        return dict(kind="sessionDeleted", ticket=self.sid)

    def test_purge_snapshot_children_steers_and_import_without_touching_other_data(self):
        first = self.send()
        second = self.send()
        other = self.send(sid=uid())
        self.client.idle()
        parent = self.client.turns[first]
        self.client.steer_parents[uid()] = parent
        planner = dict(jid=uid(), sid=uid())
        child = dict(jid=uid(), sid=uid())
        for rec in (planner, child):
            path = self.client.runs / rec["jid"]
            path.mkdir()
            (path / "agent.json").write_text(json.dumps(dict(rec, _parent=first)))
        parent["_children"] = [child, dict(jid=other, sid=uid())]
        parent["_planner"] = planner
        self.client.save(parent)
        (self.client.runs / first / "link").symlink_to(self.project)
        copy = self.store / "Imported" / (self.sid + ".json")
        copy.parent.mkdir()
        copy.write_text("[]")
        media = self.store / "Media" / uid()
        media.parent.mkdir()
        media.write_text("附件")
        self.delete()
        self.client.idle()
        self.assertIn(self.ack, self.client.history)
        self.assertEqual(set(self.client.turns), {other})
        self.assertFalse(self.client.steer_parents)
        self.assertNotIn(self.sid, self.client.queues)
        self.assertEqual(list(self.client.runs.iterdir()), [self.client.runs / other])
        self.assertFalse(copy.exists())
        self.assertEqual(media.read_text(), "附件")
        self.assertEqual((self.project / "example").read_text(), "保留")
        self.assertEqual(self.mini.cancellations, [])
        self.delete()
        self.client.idle()
        self.assertEqual(self.client.history.count(self.ack), 2)
        with self.assertRaises(ValueError):
            self.send(jid=second)
        self.client.stop()
        self.start()
        self.client.restore()
        self.assertEqual(set(self.client.turns), {other})

    def test_stop_target_and_queue_without_interrupting_other_conversation(self):
        first = self.send(hold=True)
        self.client.event(first, "run")
        queued = self.send()
        other = self.send(sid=uid(), hold=True)
        self.client.event(other, "run")
        self.delete()
        self.client.wait(lambda: self.ack in self.client.history)
        self.assertEqual(self.mini.cancellations, [first])
        self.assertNotIn(queued, self.mini.attempts)
        self.assertEqual(set(self.client.turns), {other})
        self.assertEqual(self.client.turns[other]["phase"], "run")
        self.mini.hold_from.pop(other)
        self.client.idle()

    def test_restore_does_not_replay_or_publish_deleted_queue(self):
        first = self.send(hold=True)
        self.client.event(first, "run")
        queued = self.send()
        self.client.stop()
        self.start()
        self.client.configure_agents(dict(enabled=["claude"], deletedSessions=[self.sid]))
        self.client.restore()
        self.client.idle()
        self.assertEqual(self.mini.attempts, [first])
        self.assertEqual(self.mini.cancellations, [first])
        self.assertEqual(self.client.phases(first) + self.client.phases(queued), [])
        self.assertIn(self.ack, self.client.history)
        self.assertFalse(list(self.client.runs.iterdir()))

    def test_wait_for_merge_and_already_submitted_team_reader(self):
        group = uid()
        source = self.send(teamFlow="relay", groupID=group)
        self.client.idle()
        with block_call(engine.team_brief, "build_task_brief") as entered:
            next_job = self.send(sid=uid(), teamFlow="relay", teamInputs=[source], groupID=group)
            self.assertTrue(entered.wait(4))
            self.delete()
            self.assertNotIn(self.ack, self.client.history)
            self.assertTrue((self.client.runs / source / "turn.json").exists())
        self.client.idle()
        self.assertEqual(self.client.turns[next_job]["phase"], "done")
        self.assertIn(self.ack, self.client.history)
        self.sid = self.client.turns[next_job]["sid"]
        with block_call(engine.workflow, "apply_changes") as entered:
            self.client.command(dict(op="apply", jid=next_job))
            self.assertTrue(entered.wait(4))
            self.delete()
            self.assertNotIn(self.ack, self.client.history)
            self.assertIn(next_job, self.client.local)
        self.client.idle()
        self.assertIn(self.ack, self.client.history)

    def test_diff_worker_finishes_before_removing_stage(self):
        job = self.send()
        self.client.idle()
        stage = self.client.runs / job
        with block_call(engine.changes, "diff") as entered:
            self.client.command(dict(op="diff", jid=job, path="example"))
            self.assertTrue(entered.wait(4))
            self.delete()
            self.assertNotIn(self.ack, self.client.history)
            self.assertTrue(stage.exists())
        self.client.idle()
        self.assertIn(self.ack, self.client.history)
        self.assertFalse(stage.exists())
        self.assertFalse(self.client.stage_users)

    def test_bad_id_and_interrupted_purge(self):
        for value in ("../", None, "G" * 32, "a" * 33):
            with self.assertRaises(ValueError):
                self.client.command(dict(op="deleteSession", sid=value))
        self.send()
        self.client.idle()
        with patch.object(engine.session_delete.shutil, "rmtree", side_effect=OSError("模拟清理失败")):
            self.delete()
            self.client.idle(allow_problem=True)
        self.assertNotIn(self.ack, self.client.history)
        self.assertTrue(any(row["kind"] == "problem" for row in self.client.history))
        self.client.stop()
        self.start()
        self.client.configure_agents(dict(enabled=["claude"], deletedSessions=[self.sid]))
        self.client.restore()
        self.client.idle()
        self.assertFalse(self.client.turns)
        self.assertFalse(list(self.client.runs.iterdir()))
        self.assertIn(self.ack, self.client.history)

    def test_import_only_and_symlinked_directory(self):
        remote = self.project / (self.sid + ".json")
        remote.write_text("原件")
        folder = self.store / "Imported"
        folder.symlink_to(self.project)
        self.delete()
        self.client.idle(allow_problem=True)
        self.assertNotIn(self.ack, self.client.history)
        self.assertEqual(remote.read_text(), "原件")
        folder.unlink()
        folder.mkdir()
        local = folder / remote.name
        local.write_text("副本")
        self.delete()
        self.client.idle(allow_problem=True)
        self.assertIn(self.ack, self.client.history)
        self.assertFalse(local.exists())
        self.assertEqual(remote.read_text(), "原件")
