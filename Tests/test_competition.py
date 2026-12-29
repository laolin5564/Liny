"""Offline model adapters, real Git blobs, real shell and isolated candidate trees."""

from __future__ import annotations

from pathlib import Path
import json
import shutil
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, uid
from test_engine_agents import FakeLocal


class CandidateTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="Liny 竞赛 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.project = self.root / "例子"
        self.project.mkdir()
        (self.project / "answer").write_text("before\n")
        (self.project / "same").write_text("fixed\n")
        self.store = self.root / "独立数据"
        self.local = FakeLocal()
        self.runner = FakeMini()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.local)
        )
        self.group = uid()
        self.start()

    def start(self):
        self.c = Probe(self.store, self.runner)
        self.addCleanup(self.c.stop)

    def member(
        self,
        command="cat answer; grep -qx right answer && grep -qx fixed same",
        **overrides,
    ):
        return (
            dict(
                op="send",
                jid=uid(),
                sid=uid(),
                groupID=self.group,
                provider="claude",
                project=str(self.project),
                prompt="修复示例",
                mode="edit",
                auto=True,
                teamFlow="competition",
                teamInputs=[],
                verificationCommand=command,
            )
            | overrides
        )

    def send(self, message, answer=b"right\n", **edits):
        jid = message["jid"]
        runner = self.runner if message["provider"] == "claude" else self.local
        runner.edits[jid] = dict(answer=answer, **edits)
        self.c.command(message)
        return jid

    def done(self, jid, state="passed", index=0):
        self.c.idle()
        turn = self.c.turns[jid]
        self.assertEqual(turn["phase"], "done", turn.get("error"))
        check = turn["verifications"][index]
        self.assertEqual(check["state"], state, check["output"])
        self.assertGreaterEqual(check["ended"], check["started"])
        log = self.c.stage(turn) / "checks" / check["id"] / "output.log"
        self.assertTrue(log.is_file())
        return turn, check

    def test_return_one_candidate_to_another_provider_preserving_origin_and_check(self):
        a = self.member()
        winner, _ = self.done(self.send(a))
        b = self.member()
        old, failed = self.done(self.send(b, b"wrong\n", special=b"B only\n"), "failed")
        (self.project / "same").write_text("local only")
        self.c.stop()
        self.start()
        self.c.restore()
        revised = dict(b, jid=uid(), provider="codex", revisionOf=old["jid"],
                       revisionCheck=failed["id"], prompt="修正错误，保留 special")
        new, _ = self.done(self.send(revised))
        self.assertFalse(new["auto"])
        self.assertEqual(self.local.jobs[new["jid"]]["files"]["special"], b"B only\n")
        self.assertEqual(self.local.jobs[new["jid"]]["files"]["same"], b"fixed\n")
        self.assertEqual({f["path"] for f in new["files"]}, {"answer", "special"})
        self.assertEqual(self.c.turns[old["jid"]]["verifications"], [failed])
        self.assertNotIn("special", self.runner.jobs[winner["jid"]]["files"])
        self.assertEqual((self.project / "same").read_text(), "local only")
        self.assertFalse((self.project / "special").exists())
        self.c.command(dict(op="apply", jid=new["jid"]))
        self.c.idle()
        self.assertEqual((self.project / "special").read_text(), "B only\n")
        self.assertEqual((self.project / "same").read_text(), "local only")

    def test_return_parallel_preserves_unmerged_base_and_missing_source_is_explicit(self):
        original = self.member(auto=False)
        for key in ("teamFlow", "teamInputs", "verificationCommand"):
            del original[key]
        jid = self.send(original, b"old\n", special=b"untouched\n")
        self.c.idle()
        (self.project / "same").write_text("new on disk")
        request = dict(original, revisionOf=jid, jid=uid(), auto=True)
        newer = self.send(request)
        self.c.idle()
        self.assertEqual(self.c.turns[newer]["phase"], "done", self.c.turns[newer]["error"])
        self.assertFalse(self.c.turns[newer]["auto"])
        self.assertEqual(self.runner.jobs[newer]["files"]["special"], b"untouched\n")
        self.assertEqual(self.runner.jobs[newer]["files"]["same"], b"fixed\n")
        self.assertFalse((self.project / "special").exists())
        shutil.rmtree(self.c.stage(self.c.turns[jid]) / "revision-base")
        lost = self.send(dict(request, jid=uid()))
        self.c.idle()
        self.assertIn("缺少完整", self.c.turns[lost]["error"])
        self.assertNotIn(lost, self.runner.jobs)

    def test_late_candidate_retry_original_and_manual_selection(self):
        a = self.member()
        x = self.send(a)
        winner, check = self.done(x)
        self.assertFalse(winner["auto"])
        self.assertEqual(winner["merge"], "preview")
        self.assertEqual(check["exitCode"], 0)
        self.assertIn("right", check["output"])
        self.assertIn("verify", self.c.phases(x))
        self.assertFalse((self.c.stage(winner) / "result").exists())
        (self.project / "same").write_text("new by user\n")
        b = self.send(self.member(provider="codex"), b"wrong\n")
        loser, fail = self.done(b, "failed")
        self.assertNotEqual(fail["exitCode"], 0)
        self.assertEqual(winner["teamSnapshot"], loser["teamSnapshot"])
        self.assertNotEqual(fail["source"], check["source"])
        self.assertEqual(self.local.jobs[b]["files"]["same"], b"fixed\n")
        self.c.command(dict(op="apply", jid=x))
        self.c.idle()
        self.assertEqual((self.project / "answer").read_text(), "right\n")
        self.assertEqual((self.project / "same").read_text(), "new by user\n")
        self.c.command(dict(op="undo", jid=x))
        self.c.idle()
        self.assertEqual((self.project / "answer").read_text(), "before\n")
        self.c.stop()
        self.start()
        self.c.restore()
        self.c.command(dict(op="verify", jid=x))
        again, newer = self.done(x, index=1)
        self.assertEqual(newer["source"], check["source"])
        self.assertEqual(again["verifications"][0], check)
        self.assertEqual(self.runner.attempts, [x])
        repeated = self.send(dict(a, jid=uid()))
        retry, result = self.done(repeated)
        self.assertEqual(retry["teamSnapshot"], winner["teamSnapshot"])
        self.assertEqual(
            self.runner.jobs[repeated]["files"], self.runner.jobs[x]["files"]
        )
        self.assertEqual(result["source"], check["source"])

    def test_concurrent_capture_only_once_and_side_effects_isolated(self):
        calls = []
        capture = engine.changes.capture

        def traced(*args):
            calls.append(str(args[0]))
            return capture(*args)

        with patch.object(engine.changes, "capture", side_effect=traced):
            command = "test ! -e scratch || exit 9; echo hello > scratch; cat answer; echo local > answer; pwd"
            a = self.send(self.member(command))
            b = self.send(self.member(command), b"other")
            first, check1 = self.done(a)
            second, check2 = self.done(b)
        self.assertEqual(calls, [str(self.project)])
        self.assertEqual(first["teamSnapshot"], second["teamSnapshot"])
        self.assertIn("right", check1["output"])
        self.assertIn("other", check2["output"])
        self.assertNotEqual(
            check1["output"].splitlines()[-1], check2["output"].splitlines()[-1]
        )
        self.assertFalse((self.project / "scratch").exists())
        self.c.command(dict(op="apply", jid=a))
        self.c.idle()
        self.assertEqual((self.project / "answer").read_text(), "right\n")
        self.assertFalse((self.project / "scratch").exists())

    def test_compacted_binaries_deletions_and_executable(self):
        p = self.project
        (p / "remove").write_bytes(b"remove")
        (p / "binary").write_bytes(b"\0a")
        download = self.runner.download

        def changed(jid, dest):
            download(jid, dest)
            (dest / "run.sh").chmod(0o755)

        self.runner.download = changed
        jid = self.send(
            self.member(
                "test ! -e remove && test -x run.sh && ./run.sh && "
                "test \"$(od -An -tx1 binary | tr -d ' ' )\" = 0062"
            ),
            remove=None,
            binary=b"\0b",
            **{"run.sh": b"#!/bin/sh\necho success\n"},
        )
        t, first = self.done(jid)
        self.assertIn("success", first["output"])
        self.assertEqual(len(t["files"]), 4)
        self.c.command(dict(op="verify", jid=jid))
        _, last = self.done(jid, index=1)
        self.assertEqual(last["source"], first["source"])
        self.assertFalse((p / "run.sh").exists())
        self.assertEqual((p / "binary").read_bytes(), b"\0a")

    def test_failed_test_is_not_a_model_failure_and_no_edits_are_explicit(self):
        jid = self.send(self.member("echo failure >&2; exit 17"), b"before\n")
        t, first = self.done(jid, "failed")
        self.assertEqual(first["exitCode"], 17)
        self.assertEqual(t["files"], [])
        self.assertEqual(t["merge"], "none")
        self.assertEqual(t["teamSnapshot"], first["source"])
        self.c.command(dict(op="verify", jid=jid, command="grep -qx before answer"))
        self.done(jid, index=1)
        self.assertEqual(self.runner.attempts.count(jid), 1)

    def test_cancel_does_not_discard_candidate_or_cancel_other_check(self):
        jid = self.send(self.member("echo started; sleep 60"))
        self.c.event(jid, "verify", lambda t: t["verifications"][0]["source"])
        t = self.c.turns[jid]
        ident = t["verifications"][0]["id"]
        self.c.command(dict(op="cancelCheck", jid=jid, checkID=uid()))
        self.assertFalse(self.c.checks.running[jid][1].is_set())
        with self.assertRaisesRegex(ValueError, "正在验收"):
            self.c.command(dict(op="verify", jid=jid, command="true"))
        self.c.command(dict(op="cancelCheck", jid=jid, checkID=ident))
        self.done(jid, "cancelled")
        self.assertEqual(t["merge"], "preview")
        self.c.command(dict(op="verify", jid=jid, command="true"))
        self.done(jid, index=1)

    def test_restore_running_check_never_replays(self):
        jid = self.send(self.member())
        t, _ = self.done(jid)
        self.c.stop()
        path = self.c.stage(t) / "turn.json"
        data = json.loads(path.read_text())
        data.update(_step="verify", phase="verify", ended=0)
        data["verifications"][0].update(
            state="running",
            exitCode=None,
            ended=0,
            command='echo "must not be run"; exit 99',
        )
        path.write_text(json.dumps(data))
        self.start()
        self.c.restore()
        self.done(jid, "interrupted")
        self.assertEqual(self.runner.attempts, [jid])
        self.assertEqual(len(self.c.turns[jid]["verifications"]), 1)

    def test_deleting_one_candidate_stops_its_retest_and_preserves_siblings(self):
        first = self.send(self.member())
        second = self.send(self.member(provider="codex"))
        left, _ = self.done(first)
        right, result = self.done(second)
        root = self.store / "Contests" / self.group
        self.c.command(dict(op="verify", jid=first, command="echo checking; sleep 60"))
        self.c.event(
            first,
            "done",
            lambda t: len(t["verifications"]) == 2 and t["verifications"][1]["source"],
        )
        self.c.command(dict(op="deleteSession", sid=left["sid"]))
        self.c.idle()
        self.assertNotIn(first, self.c.turns)
        self.assertFalse((self.c.runs / first).exists())
        self.assertTrue((root / "snapshot").is_dir())
        self.assertFalse(self.c.checks.running)
        self.c.command(dict(op="verify", jid=second))
        _, retest = self.done(second, index=1)
        self.assertEqual(retest["source"], result["source"])
        self.c.command(dict(op="deleteSession", sid=right["sid"]))
        self.c.idle()
        self.assertFalse(root.exists())
        self.assertEqual((self.project / "answer").read_text(), "before\n")

    def test_deleting_during_automatic_verification_stops_single_candidate(self):
        job = self.send(self.member("echo checking; sleep 60"))
        self.c.event(job, "verify", lambda t: t["verifications"][0]["source"])
        self.c.command(dict(op="deleteSession", sid=self.c.turns[job]["sid"]))
        self.c.idle()
        self.assertFalse(self.c.checks.running)
        self.assertNotIn(job, self.c.turns)
        self.assertFalse((self.c.runs / job).exists())
        self.assertFalse((self.store / "Contests" / self.group).exists())

    def test_regular_patch_is_testable_against_current_tree_without_writing_it(self):
        msg = self.member(auto=False)
        for k in ("teamFlow", "teamInputs", "groupID", "verificationCommand"):
            msg.pop(k)
        jid = self.send(msg)
        self.c.idle()
        (self.project / "same").write_text("updated")
        self.c.command(
            dict(op="verify", jid=jid, command="grep right answer && grep updated same")
        )
        self.done(jid)
        self.assertEqual((self.project / "answer").read_text(), "before\n")
        self.assertEqual(self.runner.attempts, [jid])

    def test_bad_or_lost_baseline_refuses_silent_recapture(self):
        jid = self.send(self.member())
        t, _ = self.done(jid)
        folder = self.store / "Contests" / self.group / "snapshot"
        (folder / "base" / "same").write_text("modified")
        self.c.command(dict(op="verify", jid=jid))
        _, failed = self.done(jid, "error", 1)
        self.assertFalse(failed["source"])
        shutil.rmtree(folder)
        retry = self.send(self.member())
        self.c.idle()
        self.assertEqual(self.c.turns[retry]["phase"], "error")
        self.assertNotIn(retry, self.runner.attempts)
        self.assertEqual(t["merge"], "preview")

    def test_corrupt_verification_does_not_lose_turn_or_promote_older_pass(self):
        jid = self.send(self.member())
        turn, _ = self.done(jid)
        turn["verifications"].append({})
        self.c.save(turn, False)
        self.c.stop()
        self.start()
        self.c.restore()
        recovered = self.c.turns[jid]
        self.assertEqual(
            [v["state"] for v in recovered["verifications"]], ["passed", "error"]
        )
        self.assertEqual(recovered["files"], turn["files"])
        self.c.command(dict(op="verify", jid=jid))
        self.done(jid, index=2)

    def test_failed_check_launch_can_be_retried_and_cannot_hang_shutdown(self):
        jid = self.send(self.member())
        t, _ = self.done(jid)
        with patch.object(engine, "atomic_json", side_effect=OSError("simulated")):
            with self.assertRaises(OSError):
                self.c.command(dict(op="verify", jid=jid))
        self.assertFalse(self.c.checks.running)
        self.assertEqual(len(t["verifications"]), 1)
        with patch.object(self.c, "background", side_effect=RuntimeError("simulated")):
            self.c.command(dict(op="verify", jid=jid))
        self.assertFalse(self.c.checks.running)
        self.assertEqual(t["verifications"][-1]["state"], "error")
        self.c.command(dict(op="verify", jid=jid))
        self.done(jid, index=2)

    def test_compaction_handles_switches_between_files_and_folders(self):
        (self.project / "old").mkdir()
        (self.project / "old" / "inner").write_text("before")
        (self.project / "new").write_text("old")
        jid = self.send(
            self.member("grep new old && grep file new/inner"),
            **{"old/inner": None, "old": b"new", "new": None, "new/inner": b"file"},
        )
        _, first = self.done(jid)
        self.c.command(dict(op="verify", jid=jid))
        _, second = self.done(jid, index=1)
        self.assertEqual(first["source"], second["source"])

    def test_rejects_mixed_commands_invalid_inputs_and_project_mismatch(self):
        for row in (
            self.member(" "),
            self.member(1),
            self.member(mode="ask"),
            self.member(teamInputs=[uid()]),
        ):
            with self.assertRaises(ValueError):
                self.c.command(row)
        jid = self.send(self.member())
        self.done(jid)
        other = self.root / "other"
        other.mkdir()
        for row in (self.member("echo different"), self.member(project=str(other))):
            with self.assertRaisesRegex(ValueError, "相同项目"):
                self.c.command(row)
        self.assertEqual(self.runner.attempts, [jid])
