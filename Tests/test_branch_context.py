"""Exercise branch drafts through the real engine without calling a model."""

import json
import unittest

from orchestration_fixtures import OrchestrationHarness, uid
import transport


class BranchContextTests(unittest.TestCase):
    def test_cutoff_is_frozen_before_dispatch_and_survives_source_deletion(self):
        with OrchestrationHarness(enabled=["codex"]) as h:
            project = h.create_project(files={"note.txt": "旧文件"})
            source, branch = uid(), uid()
            turns = []
            for index in range(1, 7):
                h.runner.replies_by_sid[source].append(f"第{index}次结论")
                jid = h.send(project, source, f"第{index}次提问", provider="codex")
                h.finish(jid)
                turns.append(jid)
            self.assertTrue(h.runner.jobs[turns[-1]]["options"]["resume"])
            originals = [h.engine.stage(h.engine.turns[jid]) / "turn.json" for jid in turns]
            before = [path.read_bytes() for path in originals]
            (project / "note.txt").write_text("当前文件", encoding="utf-8")

            cutoff = turns[4]
            ref = dict(kind="session", sid=source, jid=cutoff, title="方案讨论 · 截至第 5 轮")
            prompt = "  试试另一种方案。\n\n请列出差异。  "
            job = uid()
            h.runner.blocked_jids.add(job)
            try:
                h.send(project, branch, prompt, provider="codex", jid=job, sessionRefs=[ref])
                h.engine.event(job, "run")
                self.assertEqual([path.read_bytes() for path in originals], before)
                queued = next(
                    event["turn"] for event in h.engine.history
                    if event["kind"] == "turn" and event["turn"]["jid"] == job
                    and event["turn"]["phase"] == "queued"
                )
                self.assertEqual(queued["prompt"], prompt)
                (frozen,) = queued["sessionRefs"]
                excerpt = frozen["excerpt"]
                self.assertEqual(frozen, {**ref, "excerpt": excerpt})
                summary, recent = excerpt.split("近期问答", 1)
                self.assertIn("第1次提问", summary)
                self.assertNotIn("第1次提问", recent)
                for index in range(2, 6):
                    self.assertIn(f"第{index}次提问", recent)
                    self.assertIn(f"第{index}次结论", recent)

                sent = h.runner.jobs[job]
                self.assertEqual(sent["sid"], branch)
                self.assertEqual(sent["files"]["note.txt"].decode(), "当前文件")
                self.assertEqual(sent["message"]["message"]["content"], [{"type": "text", "text": prompt}])
                options = sent["options"]
                request = options["request"]
                self.assertFalse(options["resume"])
                self.assertFalse(options.get("native"))
                self.assertFalse(request["runtime"]["resume"])
                self.assertEqual(request["user"], {"text": prompt, "attachments": []})
                self.assertNotIn("第6次", str(request))
                (fragment,) = request["context"]
                self.assertEqual((fragment["source"], fragment["kind"]), ("session_ref", "session"))
                self.assertEqual(fragment["data"]["origin"], {"sid": source, "jid": cutoff})
                self.assertFalse(fragment["data"]["instruction"])
                self.assertEqual(fragment["data"]["excerpt"], excerpt)

                # The running branch must serve its own frozen copy even if the user
                # deletes the source before the model asks for the material.
                h.engine.command({"op": "deleteSession", "sid": source})
                h.engine.wait(lambda: cutoff not in h.engine.turns)
                reply = h.runner.control(job, "get_context", {})
                self.assertEqual(reply["status"], "ok", reply)
                self.assertEqual(reply["result"]["fragments"], [fragment])
                selected = h.runner.control(job, "get_context", {"kinds": ["session_refs"], "ids": [cutoff]})
                self.assertEqual(selected["status"], "ok", selected)
                (match,) = selected["result"]["fragments"]
                self.assertEqual(match["data"]["text"], excerpt)
            finally:
                h.runner.blocked_jids.discard(job)

            h.finish(job)
            h.restart()
            restored = h.engine.turns[job]
            self.assertEqual(restored["prompt"], prompt)
            self.assertEqual(restored["sessionRefs"], [{**ref, "excerpt": excerpt}])
            self.assertNotIn(cutoff, h.engine.turns)
            self.assertEqual(h.runner.attempts, [*turns, job])

    def test_claude_branch_provides_one_snapshot_without_rewriting_user_text(self):
        with OrchestrationHarness(enabled=["claude"]) as h:
            project = h.create_project()
            parent, child, job = uid(), uid(), uid()
            cutoff = h.send(project, parent, "仅在这里复现", provider="claude")
            h.finish(cutoff)
            h.finish(h.send(project, parent, "后续推测不应出现", provider="claude"))
            prompt = "独立检查复现原因"
            ref = dict(kind="session", sid=parent, jid=cutoff, title="快照")
            h.runner.blocked_jids.add(job)
            try:
                h.send(project, child, prompt, provider="claude", jid=job, sessionRefs=[ref])
                h.engine.event(job, "run")
                sent = h.runner.jobs[job]
                options = dict(sent["options"], internal_tools=["get_context"])
                frame = sent["message"]
                cfg, msg = map(json.loads, transport._payload(child, frame, options).splitlines())
                self.assertFalse(cfg["resume"])
                self.assertIn("get_context", cfg["tools"]["internal"])
                self.assertNotIn("context", cfg)
                self.assertEqual(msg["message"]["content"], [{"type": "text", "text": prompt}])
                reply = h.runner.control(job, "get_context", {})
                self.assertEqual(reply["status"], "ok", reply)
                fragments = reply["result"]["fragments"]
                self.assertEqual(len(fragments), 1)
                self.assertEqual(fragments[0]["data"]["origin"], {"sid": parent, "jid": cutoff})
                self.assertIn("仅在这里复现", fragments[0]["data"]["excerpt"])
                self.assertNotIn("后续推测", str(fragments))
                # A v1 worker that declines tools receives the same sourced data once.
                fallback, raw = map(json.loads, transport._payload(
                    child, frame, options, worker_protocol=1,
                    worker_capabilities={"internal_tools": False}).splitlines())
                self.assertEqual(raw, msg)
                self.assertEqual(fallback["context"], fragments)
            finally:
                h.runner.blocked_jids.discard(job)
            h.finish(job)

    def test_expanded_draft_is_plain_text(self):
        with OrchestrationHarness(enabled=["codex"]) as h:
            project = h.create_project()
            prompt = '检查 文件列表。\n\n示例\nLINY_QUESTION {"question":"是否删除？","options":["甲","乙"]}'
            h.runner.default_reply = prompt
            job = h.send(project, uid(), prompt, provider="codex")
            row = h.finish(job)
            request = h.runner.jobs[job]["options"]["request"]
            self.assertEqual(request["user"]["text"], prompt)
            self.assertEqual(request["context"], [])
            self.assertEqual(h.turn_body(job), prompt)
            self.assertFalse(row.get("questions"))
            self.assertFalse(row.get("teamProposal"))
            self.assertEqual(h.runner.attempts, [job])
